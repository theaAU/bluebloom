// A clock for tests that would otherwise wait in real time. A test that links this file has its own and the engine's time,
// waiting, thread and dispatch calls bound to the versions below. System frameworks keep the real ones.
//
// Threads, sockets and mutexes are real, but only one thread runs at a time, and it gives up its turn only inside one of these
// calls. Time moves only when every thread waits: it then jumps to the earliest deadline. A run is therefore the same each time.
// A missed wake-up, a deadlock, a wait in a call not listed here and dispatch misuse that crashes a real process stop the test
// with a list of its threads.
//
// It cannot show races between threads running at the same moment, how long computing takes, timers firing late, spurious
// wake-ups or wrong queue priorities. A new waiting or time call in the engine has to be added here. NSDate, NSTimer and
// NSThread sleep are not supported: they keep real time or never fire, without a message. Blocks the system itself puts on the
// main queue never run.
//
// After changing this file, also run the tests on the real clock:
// bazelisk test //tools/codectest:idle_suspend_realtime //tools/codectest:output_switch_wait_realtime //tools/codectest:waiting_teardown_realtime //tools/codectest:link_settle_realtime
// bazelisk build //tools/codectest:streamer_pacing_realtime && bazel-bin/tools/codectest/streamer_pacing_realtime
// The last line runs the scenarios of streamer_pacing (about 2 minutes), because STREAMER_TEST_REALTIME is not set. A busy Mac
// can fail the late-25ms and congested ones.

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <objc/runtime.h>
#include <os/workgroup.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

#define REAL(name) ((__typeof__(&name))RealSymbol(#name))

enum { kMaxWaitedFDs = 64, kStuckSeconds = 30, kMaxSwitchesAtOneTime = 1000000 };
static const double kLongestRunSeconds = 240;
static const uint64_t kForever = UINT64_MAX;
static const uint64_t kFirstTick = 1000000000000;
static const uint64_t kReadAgainNanoseconds = 100000;
static const CFAbsoluteTime kFirstAbsoluteTime = 800000000;

typedef struct Thread {
    struct Thread *next;
    semaphore_t wake;
    pthread_t pthread;
    void *(*entry)(void *);
    void *argument;
    void *result;
    const char *call;
    const void *object;
    const void *queue;
    uint64_t deadline;
    uint64_t order;
    struct pollfd fds[kMaxWaitedFDs];
    nfds_t fdCount;
    BOOL ready;
    BOOL signalled;
    BOOL finished;
    BOOL detached;
} Thread;

static _Atomic uint64_t gNow = kFirstTick;
static _Atomic uint64_t gSwitches;
static uint64_t gOrder, gSwitchesAtThisTime;
static Thread gMainThread = { .ready = YES, .call = "running" };
static Thread *gThreads = &gMainThread;
static Thread *_Atomic gCurrent = &gMainThread;
static _Thread_local Thread *tSelf;

static void *RealSymbol(const char *name) {
    void *symbol = dlsym(RTLD_NEXT, name);
    if (!symbol) abort();
    return symbol;
}

static double Elapsed(void) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    return (double)(gNow - kFirstTick) * timebase.numer / timebase.denom / 1e9;
}

static void Die(const char *reason) {
    fflush(stdout);
    fprintf(stderr, "virtual clock: %s at %.6f s\n", reason, Elapsed());
    for (Thread *thread = gThreads; thread; thread = thread->next) {
        if (thread->finished) continue;
        char name[64] = "";
        if (thread->pthread) pthread_getname_np(thread->pthread, name, sizeof name);
        fprintf(stderr, "  %s%s %s on %p, %llu fds\n", thread == gCurrent ? "* " : "  ", name[0] ? name : "(unnamed)", thread->call,
                thread->object, (unsigned long long)thread->fdCount);
    }
    abort();
}

static Thread *Self(const char *call) {
    if (!tSelf) {
        fprintf(stderr, "virtual clock: %s called on a thread it does not run\n", call);
        abort();
    }
    return tSelf;
}

static uint64_t TicksFromNanoseconds(uint64_t nanoseconds) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    return (nanoseconds * timebase.denom + timebase.numer - 1) / timebase.numer;
}

static uint64_t After(uint64_t ticks) {
    uint64_t now = gNow;
    return ticks > kForever - now ? kForever : now + ticks;
}

static void MakeReady(Thread *thread, BOOL signalled) {
    thread->ready = YES;
    thread->signalled = signalled;
    thread->order = ++gOrder;
}

static void PollWaitingThreads(void) {
    static struct pollfd *fds;
    static size_t capacity;
    size_t count = 0;
    for (Thread *thread = gThreads; thread; thread = thread->next) {
        if (thread->ready || thread->finished || !thread->fdCount) continue;
        if (count + thread->fdCount > capacity) fds = realloc(fds, (capacity = count + thread->fdCount) * sizeof *fds);
        memcpy(fds + count, thread->fds, thread->fdCount * sizeof *fds);
        count += thread->fdCount;
    }
    if (!count || REAL(poll)(fds, (nfds_t)count, 0) <= 0) return;
    size_t index = 0;
    for (Thread *thread = gThreads; thread; thread = thread->next) {
        if (thread->ready || thread->finished || !thread->fdCount) continue;
        BOOL ready = NO;
        for (nfds_t i = 0; i < thread->fdCount; i++) ready |= fds[index++].revents != 0;
        if (ready) MakeReady(thread, YES);
    }
}

static Thread *NextThread(void) {
    for (;;) {
        PollWaitingThreads();
        Thread *first = NULL;
        uint64_t earliest = kForever;
        for (Thread *thread = gThreads; thread; thread = thread->next) {
            if (thread->finished) continue;
            if (!thread->ready) earliest = MIN(earliest, thread->deadline);
            else if (!first || thread->order < first->order) first = thread;
        }
        if (first) return first;
        if (earliest == kForever) Die("every thread waits and nothing is due, a wake-up is missing");
        if (earliest > gNow) {
            gNow = earliest;
            gSwitchesAtThisTime = 0;
            if (Elapsed() > kLongestRunSeconds) Die("the test runs far longer than any should, a thread may wait forever");
        }
        for (Thread *thread = gThreads; thread; thread = thread->next) {
            if (!thread->finished && !thread->ready && thread->deadline <= gNow) MakeReady(thread, NO);
        }
    }
}

static void SwitchFrom(Thread *self) {
    Thread *next = NextThread();
    gSwitches++;
    if (++gSwitchesAtThisTime > kMaxSwitchesAtOneTime) Die("threads keep running without time passing");
    if (next == self) return;
    gCurrent = next;
    if (self->finished) {
        semaphore_signal(next->wake);
        return;
    }
    if (semaphore_wait_signal(self->wake, next->wake) == KERN_SUCCESS) return;
    while (semaphore_wait(self->wake) != KERN_SUCCESS) {}
}

static BOOL Wait(const char *call, const void *object, uint64_t deadline) {
    Thread *self = Self(call);
    self->call = call;
    self->object = object;
    self->deadline = deadline;
    self->ready = NO;
    SwitchFrom(self);
    self->call = "running";
    self->object = NULL;
    self->fdCount = 0;
    return self->signalled;
}

static BOOL WakeOne(const void *object) {
    Thread *first = NULL;
    for (Thread *thread = gThreads; thread; thread = thread->next) {
        if (thread->finished || thread->ready || thread->object != object) continue;
        if (!first || thread->order < first->order) first = thread;
    }
    if (first) MakeReady(first, YES);
    return first != NULL;
}

static void *WatchForStuckThread(void *unused) {
    uint64_t seen = 0;
    for (int seconds = 0;; seconds++) {
        REAL(nanosleep)(&(struct timespec){ .tv_sec = 1 }, NULL);
        uint64_t switches = gSwitches;
        if (switches != seen) seconds = 0;
        seen = switches;
        if (seconds >= kStuckSeconds) Die("the running thread waits in a call the clock does not replace");
    }
    return NULL;
}

__attribute__((constructor)) static void StartClock(void) {
    tSelf = &gMainThread;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    gMainThread.pthread = pthread_self();
    semaphore_create(mach_task_self(), &gMainThread.wake, SYNC_POLICY_FIFO, 0);
    pthread_t watcher;
    REAL(pthread_create)(&watcher, NULL, WatchForStuckThread, NULL);
}

#pragma mark - Time

uint64_t mach_absolute_time(void) { return tSelf ? atomic_fetch_add(&gNow, 1) + 1 : gNow; }

kern_return_t mach_wait_until(uint64_t deadline) {
    if (deadline > gNow) Wait("mach_wait_until", NULL, deadline);
    return KERN_SUCCESS;
}

int usleep(useconds_t microseconds) {
    Wait("usleep", NULL, After(TicksFromNanoseconds((uint64_t)microseconds * 1000)));
    return 0;
}

int nanosleep(const struct timespec *wait, struct timespec *left) {
    Wait("nanosleep", NULL, After(TicksFromNanoseconds((uint64_t)wait->tv_sec * NSEC_PER_SEC + (uint64_t)wait->tv_nsec)));
    if (left) *left = (struct timespec){ 0 };
    return 0;
}

CFAbsoluteTime CFAbsoluteTimeGetCurrent(void) { return kFirstAbsoluteTime + Elapsed(); }

int os_workgroup_interval_start(os_workgroup_interval_t interval, uint64_t start, uint64_t deadline, os_workgroup_interval_data_t data) {
    if (start > gNow || deadline <= start) return EINVAL;
    uint64_t now = REAL(mach_absolute_time)();
    return REAL(os_workgroup_interval_start)(interval, now, now + (deadline - start), data);
}

#pragma mark - Threads and locks

static void Forget(Thread *thread) {
    Thread **link = &gThreads;
    while (*link != thread) link = &(*link)->next;
    *link = thread->next;
}

static void Free(Thread *thread) {
    semaphore_destroy(mach_task_self(), thread->wake);
    free(thread);
}

static void *RunThread(void *context) {
    Thread *self = context;
    tSelf = self;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    while (semaphore_wait(self->wake) != KERN_SUCCESS) {}
    self->call = "running";
    self->result = self->entry(self->argument);
    void *result = self->result;
    BOOL detached = self->detached;
    self->finished = YES;
    WakeOne(self);
    if (detached) Forget(self);
    SwitchFrom(self);
    if (detached) Free(self);
    return result;
}

int pthread_create(pthread_t *pthread, const pthread_attr_t *attributes, void *(*entry)(void *), void *argument) {
    Self("pthread_create");
    Thread *thread = calloc(1, sizeof *thread);
    thread->entry = entry;
    thread->argument = argument;
    thread->call = "starting";
    int state = PTHREAD_CREATE_JOINABLE;
    if (attributes) pthread_attr_getdetachstate(attributes, &state);
    thread->detached = state == PTHREAD_CREATE_DETACHED;
    semaphore_create(mach_task_self(), &thread->wake, SYNC_POLICY_FIFO, 0);
    int error = REAL(pthread_create)(&thread->pthread, attributes, RunThread, thread);
    if (error) {
        Free(thread);
        return error;
    }
    *pthread = thread->pthread;
    MakeReady(thread, YES);
    Thread **end = &gThreads;
    while (*end) end = &(*end)->next;
    *end = thread;
    return 0;
}

int pthread_join(pthread_t pthread, void **result) {
    Thread *thread = gThreads;
    while (thread && (thread->detached || !pthread_equal(thread->pthread, pthread))) thread = thread->next;
    if (!thread) return ESRCH;
    while (!thread->finished) Wait("pthread_join", thread, kForever);
    int error = REAL(pthread_join)(pthread, result);
    Forget(thread);
    Free(thread);
    return error;
}

int pthread_mutex_lock(pthread_mutex_t *mutex) {
    int error;
    while ((error = pthread_mutex_trylock(mutex)) == EBUSY) Wait("pthread_mutex_lock", mutex, kForever);
    return error;
}

int pthread_mutex_unlock(pthread_mutex_t *mutex) {
    Self("pthread_mutex_unlock");
    int error = REAL(pthread_mutex_unlock)(mutex);
    WakeOne(mutex);
    return error;
}

int pthread_cond_signal(pthread_cond_t *condition) {
    Self("pthread_cond_signal");
    WakeOne(condition);
    return 0;
}

int pthread_cond_broadcast(pthread_cond_t *condition) {
    Self("pthread_cond_broadcast");
    while (WakeOne(condition)) {}
    return 0;
}

int pthread_cond_wait(pthread_cond_t *condition, pthread_mutex_t *mutex) {
    pthread_mutex_unlock(mutex);
    Wait("pthread_cond_wait", condition, kForever);
    return pthread_mutex_lock(mutex);
}

int pthread_cond_timedwait_relative_np(pthread_cond_t *condition, pthread_mutex_t *mutex, const struct timespec *wait) {
    uint64_t deadline = After(TicksFromNanoseconds((uint64_t)wait->tv_sec * NSEC_PER_SEC + (uint64_t)wait->tv_nsec));
    pthread_mutex_unlock(mutex);
    BOOL signalled = Wait("pthread_cond_timedwait_relative_np", condition, deadline);
    pthread_mutex_lock(mutex);
    return signalled ? 0 : ETIMEDOUT;
}

int poll(struct pollfd *fds, nfds_t count, int milliseconds) {
    int ready = REAL(poll)(fds, count, 0);
    if (ready != 0 || milliseconds == 0) return ready;
    Thread *self = Self("poll");
    if (count > kMaxWaitedFDs) Die("too many file descriptors in one poll");
    memcpy(self->fds, fds, count * sizeof *fds);
    self->fdCount = count;
    Wait("poll", NULL, milliseconds < 0 ? kForever : After(TicksFromNanoseconds((uint64_t)milliseconds * NSEC_PER_MSEC)));
    return REAL(poll)(fds, count, 0);
}

#pragma mark - Dispatch

@class VirtualSource;

@interface VirtualQueue : NSObject {
  @public
    NSMutableArray<dispatch_block_t> *_blocks;
    NSMutableArray<NSArray *> *_delayed;
    NSPointerArray *_sources;
    BOOL _hasThread;
}
@end

@implementation VirtualQueue
- (instancetype)init {
    if ((self = [super init])) {
        _blocks = [NSMutableArray array];
        _delayed = [NSMutableArray array];
        _sources = [NSPointerArray pointerArrayWithOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
    }
    return self;
}
@end

@interface VirtualSource : NSObject {
  @public
    VirtualQueue *_queue;
    int _fd;
    uint64_t _due, _interval;
    dispatch_block_t _handler, _cancelHandler;
    BOOL _resumed, _cancelled;
}
@end

@implementation VirtualSource
- (void)leaveQueue {
    for (NSUInteger i = 0; i < _queue->_sources.count; i++) {
        if ([_queue->_sources pointerAtIndex:i] != (__bridge void *)self) continue;
        [_queue->_sources removePointerAtIndex:i];
        return;
    }
}
- (void)dealloc {
    if (!_resumed) Die("a dispatch source was released without being resumed");
    Self("the release of a dispatch source");
    [self leaveQueue];
}
@end

@interface VirtualSemaphore : NSObject {
  @public
    intptr_t _count, _initialCount;
}
@end
@implementation VirtualSemaphore
- (void)dealloc {
    if (_count < _initialCount) Die("a dispatch semaphore was released while in use");
}
@end

static VirtualQueue *MainQueue(void) {
    static VirtualQueue *queue;
    if (!queue) {
        queue = [VirtualQueue new];
        queue->_hasThread = YES;
        gMainThread.queue = (__bridge void *)queue;
    }
    return queue;
}

static const char kQueueKey;

static VirtualQueue *SerialQueue(dispatch_queue_t queue) {
    return queue == dispatch_get_main_queue() ? MainQueue() : objc_getAssociatedObject(queue, &kQueueKey);
}

static dispatch_block_t TakeBlock(VirtualQueue *queue) {
    dispatch_block_t block = queue->_blocks.firstObject;
    if (block) {
        [queue->_blocks removeObjectAtIndex:0];
        return block;
    }
    NSArray *first = queue->_delayed.firstObject;
    if (first && [first[0] unsignedLongLongValue] <= gNow) {
        [queue->_delayed removeObjectAtIndex:0];
        return first[1];
    }
    for (NSUInteger i = 0; i < queue->_sources.count; i++) {
        VirtualSource *source = (__bridge VirtualSource *)[queue->_sources pointerAtIndex:i];
        if (!source->_resumed || !source->_handler) continue;
        if (source->_due > gNow) continue;
        if (source->_fd >= 0) {
            struct pollfd fd = { .fd = source->_fd, .events = POLLIN };
            if (REAL(poll)(&fd, 1, 0) <= 0) continue;
            source->_due = After(TicksFromNanoseconds(kReadAgainNanoseconds));
        } else {
            uint64_t missed = source->_interval == kForever ? 0 : (gNow - source->_due) / source->_interval;
            source->_due = source->_interval == kForever ? kForever : source->_due + (missed + 1) * source->_interval;
        }
        [queue->_sources removePointerAtIndex:i];
        [queue->_sources addPointer:(__bridge void *)source];
        return ^{ source->_handler(); };
    }
    return nil;
}

static void WaitForBlock(VirtualQueue *queue, const char *call, uint64_t deadline) {
    Thread *self = Self(call);
    if (queue->_delayed.count) deadline = MIN(deadline, [queue->_delayed.firstObject[0] unsignedLongLongValue]);
    for (NSUInteger i = 0; i < queue->_sources.count; i++) {
        VirtualSource *source = (__bridge VirtualSource *)[queue->_sources pointerAtIndex:i];
        if (!source->_resumed || !source->_handler) continue;
        if (source->_fd < 0 || source->_due > gNow) deadline = MIN(deadline, source->_due);
        else if (self->fdCount == kMaxWaitedFDs) Die("too many read sources on one queue");
        else self->fds[self->fdCount++] = (struct pollfd){ .fd = source->_fd, .events = POLLIN };
    }
    Wait(call, (__bridge void *)queue, deadline);
}

static void *RunQueue(void *context) {
    VirtualQueue *queue = (__bridge_transfer VirtualQueue *)context;
    tSelf->queue = (__bridge void *)queue;
    for (;;) {
        @autoreleasepool {
            dispatch_block_t block = TakeBlock(queue);
            if (block) block();
            else WaitForBlock(queue, "dispatch queue", kForever);
        }
    }
    return NULL;
}

static void *RunBlock(void *context) {
    @autoreleasepool {
        ((__bridge_transfer dispatch_block_t)context)();
    }
    return NULL;
}

static void StartThread(void *(*entry)(void *), id context) {
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_t thread;
    if (pthread_create(&thread, &attributes, entry, (__bridge_retained void *)context)) Die("no thread for a dispatch queue");
    pthread_attr_destroy(&attributes);
}

static void QueueChanged(VirtualQueue *queue, const char *call) {
    Self(call);
    if (!queue->_hasThread) {
        queue->_hasThread = YES;
        StartThread(RunQueue, queue);
    }
    WakeOne((__bridge void *)queue);
}

dispatch_queue_t dispatch_queue_create(const char *label, dispatch_queue_attr_t attributes) {
    dispatch_queue_t queue = REAL(dispatch_queue_create)(label, attributes);
    if (strstr(object_getClassName(queue), "concurrent")) Die("a concurrent dispatch queue, which the clock does not know");
    objc_setAssociatedObject(queue, &kQueueKey, [VirtualQueue new], OBJC_ASSOCIATION_RETAIN);
    return queue;
}

void dispatch_async(dispatch_queue_t target, dispatch_block_t block) {
    Self("dispatch_async");
    VirtualQueue *queue = SerialQueue(target);
    if (!queue) {
        StartThread(RunBlock, [block copy]);
        return;
    }
    [queue->_blocks addObject:[block copy]];
    QueueChanged(queue, "dispatch_async");
}

void dispatch_sync(dispatch_queue_t target, dispatch_block_t work) {
    VirtualQueue *queue = SerialQueue(target);
    if (queue && Self("dispatch_sync")->queue == (__bridge void *)queue) Die("dispatch_sync on the queue the thread is running");
    dispatch_block_t block = [work copy];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(target, ^{
        block();
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
}

dispatch_time_t dispatch_time(dispatch_time_t when, int64_t nanoseconds) {
    if (when == DISPATCH_TIME_FOREVER) return when;
    uint64_t from = when == DISPATCH_TIME_NOW ? gNow : when;
    return nanoseconds < 0 ? from - TicksFromNanoseconds((uint64_t)-nanoseconds) : from + TicksFromNanoseconds((uint64_t)nanoseconds);
}

void dispatch_after(dispatch_time_t when, dispatch_queue_t target, dispatch_block_t block) {
    VirtualQueue *queue = SerialQueue(target);
    if (!queue) {
        dispatch_async(target, ^{
            mach_wait_until(when);
            block();
        });
        return;
    }
    NSUInteger index = queue->_delayed.count;
    while (index > 0 && [queue->_delayed[index - 1][0] unsignedLongLongValue] > when) index--;
    [queue->_delayed insertObject:@[@(when), [block copy]] atIndex:index];
    QueueChanged(queue, "dispatch_after");
}

dispatch_source_t dispatch_source_create(dispatch_source_type_t type, uintptr_t handle, uintptr_t mask, dispatch_queue_t target) {
    if (type != DISPATCH_SOURCE_TYPE_TIMER && type != DISPATCH_SOURCE_TYPE_READ) Die("a dispatch source type the clock does not know");
    VirtualSource *source = [VirtualSource new];
    source->_queue = SerialQueue(target) ?: [VirtualQueue new];
    source->_fd = type == DISPATCH_SOURCE_TYPE_READ ? (int)handle : -1;
    source->_due = source->_fd >= 0 ? 0 : kForever;
    source->_interval = kForever;
    [source->_queue->_sources addPointer:(__bridge void *)source];
    return (dispatch_source_t)source;
}

void dispatch_source_set_event_handler(dispatch_source_t source, dispatch_block_t handler) {
    VirtualSource *virtual = (VirtualSource *)source;
    virtual->_handler = [handler copy];
}

void dispatch_source_set_cancel_handler(dispatch_source_t source, dispatch_block_t handler) {
    VirtualSource *virtual = (VirtualSource *)source;
    virtual->_cancelHandler = [handler copy];
}

void dispatch_source_set_timer(dispatch_source_t source, dispatch_time_t start, uint64_t interval, uint64_t leeway) {
    if (interval == 0) Die("a dispatch timer with interval 0, which the clock does not know");
    VirtualSource *virtual = (VirtualSource *)source;
    virtual->_due = start == DISPATCH_TIME_NOW ? gNow : start;
    virtual->_interval = interval == DISPATCH_TIME_FOREVER ? kForever : TicksFromNanoseconds(interval);
    if (virtual->_resumed) QueueChanged(virtual->_queue, "dispatch_source_set_timer");
}

void dispatch_resume(dispatch_object_t object) {
    VirtualSource *source = (VirtualSource *)object;
    if (![source isKindOfClass:VirtualSource.class]) Die("dispatch_resume on something other than a source");
    if (source->_resumed) Die("a dispatch source was resumed twice");
    source->_resumed = YES;
    QueueChanged(source->_queue, "dispatch_resume");
}

void dispatch_source_cancel(dispatch_source_t object) {
    VirtualSource *source = (VirtualSource *)object;
    if (source->_cancelled) return;
    source->_cancelled = YES;
    [source leaveQueue];
    dispatch_block_t cancelled = source->_cancelHandler;
    [source->_queue->_blocks addObject:^{
        source->_handler = nil;
        source->_cancelHandler = nil;
        if (cancelled) cancelled();
    }];
    QueueChanged(source->_queue, "dispatch_source_cancel");
}

dispatch_semaphore_t dispatch_semaphore_create(intptr_t count) {
    VirtualSemaphore *semaphore = [VirtualSemaphore new];
    semaphore->_count = semaphore->_initialCount = count;
    return (dispatch_semaphore_t)semaphore;
}

intptr_t dispatch_semaphore_signal(dispatch_semaphore_t object) {
    Self("dispatch_semaphore_signal");
    VirtualSemaphore *semaphore = (VirtualSemaphore *)object;
    semaphore->_count++;
    WakeOne((__bridge void *)semaphore);
    return 0;
}

intptr_t dispatch_semaphore_wait(dispatch_semaphore_t object, dispatch_time_t deadline) {
    VirtualSemaphore *semaphore = (VirtualSemaphore *)object;
    while (semaphore->_count <= 0) {
        if (deadline <= gNow) return 1;
        Wait("dispatch_semaphore_wait", (__bridge void *)semaphore, deadline);
    }
    semaphore->_count--;
    return 0;
}

dispatch_group_t dispatch_group_create(void) { return (dispatch_group_t)[VirtualSemaphore new]; }

void dispatch_group_async(dispatch_group_t object, dispatch_queue_t target, dispatch_block_t block) {
    VirtualSemaphore *group = (VirtualSemaphore *)object;
    group->_count++;
    dispatch_async(target, ^{
        block();
        group->_count--;
        WakeOne((__bridge void *)group);
    });
}

intptr_t dispatch_group_wait(dispatch_group_t object, dispatch_time_t deadline) {
    VirtualSemaphore *group = (VirtualSemaphore *)object;
    while (group->_count > 0) {
        if (deadline <= gNow) return 1;
        Wait("dispatch_group_wait", (__bridge void *)group, deadline);
    }
    return 0;
}

#pragma mark - Main run loop

static BOOL gRunLoopStopped;

void CFRunLoopStop(CFRunLoopRef loop) {
    if (loop != CFRunLoopGetMain()) Die("CFRunLoopStop on a run loop other than the main one");
    Self("CFRunLoopStop");
    gRunLoopStopped = YES;
    WakeOne((__bridge void *)MainQueue());
}

CFRunLoopRunResult CFRunLoopRunInMode(CFRunLoopMode mode, CFTimeInterval seconds, Boolean returnAfterSourceHandled) {
    if (tSelf != &gMainThread) Die("CFRunLoopRunInMode off the main thread");
    uint64_t deadline = seconds > 1e6 ? kForever : After(TicksFromNanoseconds((uint64_t)(MAX(seconds, 0) * NSEC_PER_SEC)));
    gRunLoopStopped = NO;
    for (;;) {
        @autoreleasepool {
            dispatch_block_t block = TakeBlock(MainQueue());
            if (block) block();
            if (gRunLoopStopped) return kCFRunLoopRunStopped;
            if (block && returnAfterSourceHandled) return kCFRunLoopRunHandledSource;
            if (block) continue;
            if (gNow >= deadline) return kCFRunLoopRunTimedOut;
            WaitForBlock(MainQueue(), "CFRunLoopRunInMode", deadline);
        }
    }
}
