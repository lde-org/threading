#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#define EXPORT __declspec(dllexport)
#define MUTEX CRITICAL_SECTION
#define COND CONDITION_VARIABLE
#define MUTEX_INIT(m) InitializeCriticalSection(m)
#define MUTEX_DESTROY(m) DeleteCriticalSection(m)
#define MUTEX_LOCK(m) EnterCriticalSection(m)
#define MUTEX_UNLOCK(m) LeaveCriticalSection(m)
#define COND_INIT(c) InitializeConditionVariable(c)
#define COND_WAIT(c, m) SleepConditionVariableCS(c, m, INFINITE)
#define COND_SIGNAL(c) WakeConditionVariable(c)
#define COND_WAKE(c) WakeAllConditionVariable(c)
#define COND_DESTROY(c)
#define ATOMIC_SET(p, v) InterlockedExchange((volatile LONG*)(p), v)
#define ATOMIC_LOAD(p) InterlockedCompareExchange((volatile LONG*)(p), 0, 0)
#define ATOMIC_INC(p) InterlockedIncrement((volatile LONG*)(p))
#define ATOMIC_DEC(p) InterlockedDecrement((volatile LONG*)(p))
#elif defined(__EMSCRIPTEN__)
/* A page has one thread, so its threads take turns on it: see "Turns" below. Nothing else runs
 * while one of these functions does. */
#include <time.h>
#include <unistd.h>
#define EXPORT __attribute__((visibility("default")))
#define MUTEX char
#define COND char
#define MUTEX_INIT(m) ((void)(m))
#define MUTEX_DESTROY(m) ((void)(m))
#define MUTEX_LOCK(m) ((void)(m))
#define MUTEX_UNLOCK(m) ((void)(m))
#define COND_INIT(c) ((void)(c), 0)
#define COND_WAIT(c, m) ((void)(m))
#define COND_SIGNAL(c) ((void)(c))
#define COND_WAKE(c) ((void)(c))
#define COND_DESTROY(c) ((void)(c))
#define ATOMIC_SET(p, v) (*(p) = (v))
#define ATOMIC_LOAD(p) (*(p))
#define ATOMIC_INC(p) (++*(p))
#define ATOMIC_DEC(p) (--*(p))
#else
#include <pthread.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <dlfcn.h>
#endif
#define EXPORT __attribute__((visibility("default")))
#define MUTEX pthread_mutex_t
#define COND pthread_cond_t
#define MUTEX_INIT(m) pthread_mutex_init(m, NULL)
#define MUTEX_DESTROY(m) pthread_mutex_destroy(m)
#define MUTEX_LOCK(m) pthread_mutex_lock(m)
#define MUTEX_UNLOCK(m) pthread_mutex_unlock(m)
#define COND_INIT(c) pthread_cond_init(c, NULL)
#define COND_WAIT(c, m) pthread_cond_wait(c, m)
#define COND_SIGNAL(c) pthread_cond_signal(c)
#define COND_WAKE(c) pthread_cond_broadcast(c)
#define COND_DESTROY(c) pthread_cond_destroy(c)
#define ATOMIC_SET(p, v) __atomic_store_n((p), v, __ATOMIC_RELEASE)
#define ATOMIC_LOAD(p) __atomic_load_n((p), __ATOMIC_ACQUIRE)
#define ATOMIC_INC(p) __atomic_add_fetch((p), 1, __ATOMIC_RELAXED)
#define ATOMIC_DEC(p) __atomic_sub_fetch((p), 1, __ATOMIC_ACQ_REL)
#endif

typedef struct lua_State lua_State;
typedef int (*lua_cfunc)(lua_State*);
typedef struct threading_api {
	lua_State* (*newstate)(void);
	void (*openlibs)(lua_State*);
	int (*loadbufferx)(lua_State*, const char*, size_t, const char*, const char*);
	void (*pushlstring)(lua_State*, const char*, size_t);
	int (*pcall)(lua_State*, int, int, int);
	const char* (*tolstring)(lua_State*, int, size_t*);
	void (*close)(lua_State*);
	void (*preload)(lua_State*);
	void (*settop)(lua_State*, int);
} threading_api;

typedef struct threading_job {
	char* output;
	size_t output_len;
	char* error;
	size_t error_len;
	int done;
	threading_api api;
	char* runner;
	size_t runner_len;
	char* input;
	size_t input_len;
	/* Set by threading_detach, under pool_lock: the worker frees the job when it finishes, and
	 * gives back the references the spawn took for the channels and shared buffers it was handed. */
	int detached;
	struct threading_channel** channels;
	int channel_count;
	struct threading_shared** shared;
	int shared_count;
	int instance; /* Runs it, in a browser: see "Apart". */
	struct threading_job* next_apart;
} threading_job;

typedef struct threading_message {
	struct threading_message* next;
	size_t len;
	char* bytes;
} threading_message;

typedef struct threading_channel {
	MUTEX lock;
	COND wake;
	threading_message* head;
	threading_message* tail;
	unsigned char* slots;
	int elem_size;
	int capacity;
	int head_index;
	int tail_index;
	int count;
	int closed;
	int pending;
	int waiters;
	int refs;
	/* The last timed wait on this channel ran out with nothing arriving. A channel polled on a
	 * clock -- a loop that wakes every 20 ms and is rarely sent anything -- would otherwise spin
	 * for a message on every wake, which costs far more than the wake itself. A wait that ends
	 * with a message turns the spin back on, so a request/reply channel keeps its fast path. */
	int idle;
#ifdef __EMSCRIPTEN__
	/* The number both ends of a channel to another instance know it by, or 0: see "Apart". What is
	 * pushed goes there. */
	int link;
	int instance;
	struct threading_channel* next_link;
#endif
} threading_channel;
#if defined(__x86_64__) || defined(__i386__)
#define CPU_RELAX() __asm__ __volatile__("pause")
#elif defined(__aarch64__)
#define CPU_RELAX() __asm__ __volatile__("yield")
#else
#define CPU_RELAX() ((void)0)
#endif

static void spin_for_message(threading_channel* c)
{
	for (int spin = 0; spin < 2000; ++spin) {
		if (ATOMIC_LOAD(&c->pending) != 0 || ATOMIC_LOAD(&c->closed) != 0) {
			return;
		}
		CPU_RELAX();
	}
}

#ifdef __EMSCRIPTEN__
/* The Lua side has waited already, where it could give its turn away. */
static void wait_locked(threading_channel* c, long long ms)
{
	(void)c;
	(void)ms;
}
#else
static void wait_locked(threading_channel* c, long long ms)
{
	if (c->count == 0 && !c->closed && ms != 0 && !c->idle) {
		MUTEX_UNLOCK(&c->lock);
		spin_for_message(c);
		MUTEX_LOCK(&c->lock);
	}
	if (c->count != 0 || c->closed) {
		c->idle = 0;
		return;
	}
	if (ms == 0) {
		return;
	}
	if (ms < 0) {
		while (c->count == 0 && !c->closed) {
			c->waiters++;
			COND_WAIT(&c->wake, &c->lock);
			c->waiters--;
		}
		c->idle = 0;
		return;
	}
#ifdef _WIN32
	ULONGLONG started = GetTickCount64();
	while (c->count == 0 && !c->closed) {
		ULONGLONG spent = GetTickCount64() - started;
		if (spent >= (ULONGLONG)ms) {
			break;
		}
		c->waiters++;
		SleepConditionVariableCS(&c->wake, &c->lock, (DWORD)((ULONGLONG)ms - spent));
		c->waiters--;
	}
	c->idle = c->count == 0 && !c->closed;
#else
	struct timespec deadline;
	clock_gettime(CLOCK_REALTIME, &deadline);
	deadline.tv_sec += (time_t)(ms / 1000);
	deadline.tv_nsec += (long)(ms % 1000) * 1000000L;
	if (deadline.tv_nsec >= 1000000000L) {
		deadline.tv_sec++;
		deadline.tv_nsec -= 1000000000L;
	}
	while (c->count == 0 && !c->closed) {
		c->waiters++;
		int code = pthread_cond_timedwait(&c->wake, &c->lock, &deadline);
		c->waiters--;
		if (code == ETIMEDOUT) {
			break;
		}
	}
	c->idle = c->count == 0 && !c->closed;
#endif

}

#endif

typedef struct threading_owner {
	MUTEX lock;
	struct threading_shared* zero_head;
	int has_zero;
	int live;
} threading_owner;

typedef struct threading_shared {
	void* data;
	size_t size;
	int refs;
	threading_owner* owner;
	struct threading_shared* next_zero;
} threading_shared;

static char* copy_bytes(const void* src, size_t len)
{
	char* out = (char*)malloc(len ? len : 1);
	if (out != NULL && len > 0) {
		memcpy(out, src, len);
	}
	return out;
}

static void set_text(char** dst, size_t* dst_len, const char* text, size_t len)
{
	char* copy = copy_bytes(text, len);
	if (copy != NULL) {
		free(*dst);
		*dst = copy;
		*dst_len = len;
	}
}

#ifdef __EMSCRIPTEN__
/* Turns.
 *
 * Every thread has a Lua state of its own, as on other systems, and runs in a coroutine of it. A
 * thread that waits yields and says what for; one that computes is made to yield by a hook that
 * counts instructions. The page's program gives them time between its frames with threading_run,
 * and whenever it waits for one itself.
 *
 * A call into C is never interrupted: a long one holds up the page. */

/* Declared here, since other systems find these at run time. */
typedef struct lua_Debug lua_Debug;
typedef struct luaL_Reg {
	const char* name;
	lua_cfunc func;
} luaL_Reg;
extern lua_State* luaL_newstate(void);
extern void luaL_openlibs(lua_State* L);
extern int luaL_loadbufferx(lua_State* L, const char* data, size_t size, const char* name, const char* mode);
extern void luaL_register(lua_State* L, const char* name, const luaL_Reg* list);
extern void lua_close(lua_State* L);
extern lua_State* lua_newthread(lua_State* L);
extern int lua_resume(lua_State* L, int count);
extern int lua_yield(lua_State* L, int count);
extern int lua_isyieldable(lua_State* L);
extern int lua_sethook(lua_State* L, void (*hook)(lua_State*, lua_Debug*), int mask, int count);
extern void lua_settop(lua_State* L, int index);
extern void lua_setfield(lua_State* L, int index, const char* name);
extern void lua_getfield(lua_State* L, int index, const char* name);
extern void lua_pushlstring(lua_State* L, const char* data, size_t size);
extern const char* lua_tolstring(lua_State* L, int index, size_t* size);
#define LUA_YIELD 1
#define LUA_MASKCOUNT 8
#define LUA_GLOBALSINDEX (-10002)
#define LUA_REGISTRYINDEX (-10000)

/* The modules of the app that are written in C: the web host's list. */
extern __attribute__((weak)) const luaL_Reg web_modules[];

/* How long a turn is, and how many instructions pass between two looks at the clock. */
#define TURN_MS 3.0
#define HOOK_COUNT 1000

enum { WAIT_NOTHING, WAIT_MESSAGE, WAIT_ROOM, WAIT_JOB, WAIT_TIME };

typedef struct threading_wait {
	int kind;
	void* what; /* The channel or the job. */
	double until; /* When it is over anyway. Negative: never. */
} threading_wait;

typedef struct threading_worker {
	threading_job* job; /* None while it is idle. */
	lua_State* L;
	lua_State* co; /* Runs the job. */
	threading_wait wait;
	double idle_until;
	int is_running;
	struct threading_worker* next;
} threading_worker;

static MUTEX pool_lock;
static threading_worker* workers;
static threading_worker* current;
static double turn_end;
static int pool_worker_count;
static double pool_idle_ms = 10000;

static double now_ms(void)
{
	struct timespec time;
	clock_gettime(CLOCK_MONOTONIC, &time);
	return (double)time.tv_sec * 1000.0 + (double)time.tv_nsec / 1e6;
}

static int is_over(const threading_wait* wait)
{
	const threading_channel* c = (const threading_channel*)wait->what;
	switch (wait->kind) {
	case WAIT_NOTHING: return 1;
	case WAIT_MESSAGE: if (c->count > 0 || c->closed) return 1; break;
	case WAIT_ROOM: if (c->count < c->capacity || c->closed) return 1; break;
	case WAIT_JOB: if (((const threading_job*)wait->what)->done) return 1; break;
	}
	return wait->until >= 0 && now_ms() >= wait->until;
}

static void on_count(lua_State* L, lua_Debug* info)
{
	(void)info;
	/* Not out of a coroutine of the thread's own, nor through a C function. */
	if (current != NULL && L == current->co && now_ms() >= turn_end && lua_isyieldable(L)) {
		lua_yield(L, 0);
	}
}

EXPORT void threading_channel_unref(struct threading_channel* c);
EXPORT void threading_shared_unref(struct threading_shared* record);
EXPORT void threading_job_free(threading_job* job);

/* A detached job's end: nobody joins it, so the worker gives back what join would have. */
static void release_detached(threading_job* job)
{
	for (int index = 0; index < job->channel_count; ++index) {
		threading_channel_unref(job->channels[index]);
	}
	for (int index = 0; index < job->shared_count; ++index) {
		threading_shared_unref(job->shared[index]);
	}
	threading_job_free(job);
}


static void drop_worker(threading_worker* worker)
{
	threading_worker** link = &workers;
	while (*link != worker) {
		link = &(*link)->next;
	}
	*link = worker->next;
	if (worker->L != NULL) {
		lua_close(worker->L);
	}
	free(worker);
	pool_worker_count--;
}

static void begin_job(threading_worker* worker)
{
	threading_job* job = worker->job;
	lua_State* L = worker->L;
	if (L == NULL) {
		L = worker->L = luaL_newstate();
		if (L == NULL) {
			set_text(&job->error, &job->error_len, "could not create a Lua state", 28);
			return;
		}
		luaL_openlibs(L);
		if (web_modules != NULL) {
			lua_getfield(L, LUA_GLOBALSINDEX, "package");
			lua_getfield(L, -1, "preload");
			luaL_register(L, NULL, web_modules);
		}
		lua_sethook(L, on_count, LUA_MASKCOUNT, HOOK_COUNT);
	}
	lua_settop(L, 0);
	worker->co = lua_newthread(L);
	/* The Lua side has to know it, and it is not collected there. */
	lua_setfield(L, LUA_REGISTRYINDEX, "threading.thread");
}

/* One turn of a thread. */
static void step(threading_worker* worker)
{
	threading_job* job = worker->job;
	threading_worker* before = current;
	double before_end = turn_end;
	int count = 0, status = 0;
	worker->is_running = 1;
	worker->wait.kind = WAIT_NOTHING;
	if (worker->co == NULL) {
		begin_job(worker);
		if (worker->co != NULL) {
			status = luaL_loadbufferx(worker->co, job->runner, job->runner_len, "=threading", NULL);
			lua_pushlstring(worker->co, job->input, job->input_len);
			count = 1;
		}
	}
	if (worker->co != NULL) {
		current = worker;
		turn_end = now_ms() + TURN_MS;
		if (status == 0) {
			status = lua_resume(worker->co, count);
		} else {
			lua_settop(worker->co, 1); /* The message of the loader. */
		}
		current = before;
		turn_end = before_end;
		worker->is_running = 0;
		if (status == LUA_YIELD) {
			return;
		}
		size_t len = 0;
		const char* text = lua_tolstring(worker->co, -1, &len);
		if (status != 0) {
			set_text(&job->error, &job->error_len, text ? text : "unknown error", text ? len : 13);
		} else {
			set_text(&job->output, &job->output_len, text ? text : "", text ? len : 0);
		}
		worker->co = NULL;
		lua_settop(worker->L, 0);
	}
	worker->is_running = 0;
	worker->job = NULL;
	worker->idle_until = now_ms() + pool_idle_ms;
	job->done = 1;
	if (job->detached) {
		release_detached(job);
	}
	if (worker->L == NULL) {
		drop_worker(worker);
	}
}

/* Gives a turn to the next thread that has something to do. 0 if none has. */
static int run_one(void)
{
	threading_worker* worker = workers;
	while (worker != NULL) {
		threading_worker* next = worker->next;
		if (worker->job == NULL) {
			if (now_ms() >= worker->idle_until) {
				drop_worker(worker);
			}
		} else if (!worker->is_running && is_over(&worker->wait)) {
			/* To the end of the line. */
			threading_worker** link = &workers;
			while (*link != worker) {
				link = &(*link)->next;
			}
			*link = worker->next;
			while (*link != NULL) {
				link = &(*link)->next;
			}
			*link = worker;
			worker->next = NULL;
			step(worker);
			return 1;
		}
		worker = next;
	}
	return 0;
}

/* Gives turns to threads for a time, or until none has anything to do. */
EXPORT void threading_run(double milliseconds)
{
	double end = now_ms() + milliseconds;
	while (run_one() && now_ms() < end) {
	}
}

/* Whether the caller is a thread that can give its turn away: `L` is the coroutine it is in. Then
 * it has to yield, and goes on when the wait is over. If it is not, others have had their turns
 * until it was. */
EXPORT int threading_wait_begin(int kind, void* what, double milliseconds, int is_yieldable)
{
	threading_wait wait = { kind, what, milliseconds < 0 ? -1.0 : now_ms() + milliseconds };
	if (is_over(&wait)) {
		return 0;
	}
	if (current != NULL && is_yieldable) {
		current->wait = wait;
		return 1;
	}
	if (kind == WAIT_JOB && ((const threading_job*)what)->instance != 0) {
		/* Its answer only arrives between two frames. */
		return 2;
	}
	while (!is_over(&wait)) {
		if (!run_one() && wait.until < 0) {
			/* Every thread waits. One of them may only wait for the time. */
			int has_timer = 0;
			for (threading_worker* worker = workers; worker != NULL; worker = worker->next) {
				has_timer |= worker->job != NULL && !worker->is_running && worker->wait.until >= 0;
			}
			if (!has_timer) {
				return 2;
			}
		}
	}
	return 0;
}

/* Milliseconds until a thread has something to do. Negative: not before a message arrives. */
EXPORT double threading_next(void)
{
	double next = -1, now = now_ms();
	for (threading_worker* worker = workers; worker != NULL; worker = worker->next) {
		double until = worker->job == NULL ? worker->idle_until : is_over(&worker->wait) ? now : worker->wait.until;
		if (until >= 0 && (next < 0 || until - now < next)) {
			next = until > now ? until - now : 0;
		}
	}
	return next;
}

EXPORT int threading_is_thread(void)
{
	return current != NULL;
}

EXPORT threading_job* threading_start(const threading_api* api, const void* runner, size_t runner_len, const void* input, size_t input_len)
{
	(void)api;
	threading_job* job = (threading_job*)calloc(1, sizeof(threading_job));
	if (job == NULL) {
		return NULL;
	}
	job->runner = copy_bytes(runner, runner_len);
	job->runner_len = runner_len;
	job->input = copy_bytes(input, input_len);
	job->input_len = input_len;
	/* The one that was busy last, so that the others can go. */
	threading_worker* worker = NULL;
	for (threading_worker* other = workers; other != NULL; other = other->next) {
		if (other->job == NULL && (worker == NULL || other->idle_until > worker->idle_until)) {
			worker = other;
		}
	}
	if (worker == NULL && job->runner != NULL && job->input != NULL) {
		worker = (threading_worker*)calloc(1, sizeof(threading_worker));
		if (worker != NULL) {
			worker->next = workers;
			workers = worker;
			pool_worker_count++;
		}
	}
	if (worker == NULL || job->runner == NULL || job->input == NULL) {
		threading_job_free(job);
		return NULL;
	}
	worker->job = job;
	worker->wait.kind = WAIT_NOTHING;
	return job;
}

EXPORT void threading_idle_after(int milliseconds)
{
	pool_idle_ms = milliseconds < 0 ? 0 : milliseconds;
}

EXPORT int threading_worker_count(void)
{
	return pool_worker_count;
}

#else
typedef struct threading_worker {
	threading_job* job;
	threading_api api;
	COND wake;
	struct threading_worker* next_idle;
} threading_worker;

static MUTEX pool_lock;
static COND pool_done_cond;
static threading_worker* pool_idle_head;
static int pool_idle_count;
static int pool_cap;
/* Workers alive, busy or idle. */
static int pool_worker_count;
/* How long a worker with nothing to do keeps its thread and its Lua state. The state holds every
 * module its jobs loaded and the garbage they left, which is worth keeping for work that comes
 * every few seconds and is memory held for nothing after that. */
static int pool_idle_ms = 10000;
/* The clock an idle worker's deadline is read from: one that a change of the wall clock does not
 * move, where a condition variable can be told to wait on it. */
#ifndef _WIN32
#ifdef __APPLE__
#define IDLE_CLOCK CLOCK_REALTIME
#else
#define IDLE_CLOCK CLOCK_MONOTONIC
#endif
#endif

static int init_worker_wake(COND* wake)
{
#if defined(_WIN32)
	COND_INIT(wake);
	return 0;
#elif defined(__APPLE__)
	return COND_INIT(wake);
#else
	pthread_condattr_t attributes;
	if (pthread_condattr_init(&attributes) != 0) {
		return 1;
	}
	int failed = pthread_condattr_setclock(&attributes, IDLE_CLOCK) != 0 || pthread_cond_init(wake, &attributes) != 0;
	pthread_condattr_destroy(&attributes);
	return failed;
#endif
}

/* Waits under pool_lock for a job to be handed to an idle worker, once and for the whole of its
 * idle time: the thread does not wake in between. The job is what decides, not how the wait
 * ended -- threading_start takes a worker off the idle list and gives it its job under the same
 * lock, so a job that arrives as the time runs out is run, and a worker without one is still on
 * the list for the caller to take off. */
static void wait_for_job(threading_worker* worker)
{
	int ms = pool_idle_ms;
#ifdef _WIN32
	ULONGLONG started = GetTickCount64();
	while (worker->job == NULL) {
		ULONGLONG spent = GetTickCount64() - started;
		if (spent >= (ULONGLONG)ms) {
			return;
		}
		SleepConditionVariableCS(&worker->wake, &pool_lock, (DWORD)((ULONGLONG)ms - spent));
	}
#else
	struct timespec deadline;
	clock_gettime(IDLE_CLOCK, &deadline);
	deadline.tv_sec += (time_t)(ms / 1000);
	deadline.tv_nsec += (long)(ms % 1000) * 1000000L;
	if (deadline.tv_nsec >= 1000000000L) {
		deadline.tv_sec++;
		deadline.tv_nsec -= 1000000000L;
	}
	while (worker->job == NULL) {
		if (pthread_cond_timedwait(&worker->wake, &pool_lock, &deadline) == ETIMEDOUT) {
			return;
		}
	}
#endif
}

static void leave_idle_list(threading_worker* worker)
{
	threading_worker** link = &pool_idle_head;
	while (*link != worker) {
		link = &(*link)->next_idle;
	}
	*link = worker->next_idle;
	worker->next_idle = NULL;
	pool_idle_count--;
}
#ifdef _WIN32
static INIT_ONCE pool_once = INIT_ONCE_STATIC_INIT;

static void init_pool(void);

static BOOL CALLBACK pool_once_callback(PINIT_ONCE once, PVOID param, PVOID* context)
{
	(void)once;
	(void)param;
	(void)context;
	init_pool();
	return TRUE;
}

static void call_pool_once(void)
{
	InitOnceExecuteOnce(&pool_once, pool_once_callback, NULL, NULL);
}

#else
static pthread_once_t pool_once = PTHREAD_ONCE_INIT;

static void init_pool(void);

static void call_pool_once(void)
{
	pthread_once(&pool_once, init_pool);
}

#endif

static int cpu_count(void)
{
#ifdef _WIN32
	SYSTEM_INFO info;
	GetSystemInfo(&info);
	return (int)info.dwNumberOfProcessors;
#else
	long count = sysconf(_SC_NPROCESSORS_ONLN);
	return count > 0 ? (int)count : 8;
#endif

}

static void init_pool(void)
{
	MUTEX_INIT(&pool_lock);
	COND_INIT(&pool_done_cond);
	pool_cap = cpu_count();
	if (pool_cap < 1) {
		pool_cap = 1;
	}
}

static void initialize_state(const threading_api* api, lua_State* L)
{
	api->openlibs(L);
	if (api->preload != NULL) {
		api->preload(L);
	}
}

static void execute_job(lua_State* L, const threading_api* api, threading_job* job)
{
	int failed = api->loadbufferx(L, job->runner, job->runner_len, "=threading", NULL) != 0;
	if (!failed) {
		api->pushlstring(L, job->input, job->input_len);
		failed = api->pcall(L, 1, 1, 0) != 0;
	}
	size_t len = 0;
	const char* text = api->tolstring(L, -1, &len);
	if (failed) {
		set_text(&job->error, &job->error_len, text ? text : "unknown error", text ? len : 13);
	} else {
		set_text(&job->output, &job->output_len, text ? text : "", text ? len : 0);
	}
	api->settop(L, 0);
}

EXPORT void threading_channel_unref(struct threading_channel* c);
EXPORT void threading_shared_unref(struct threading_shared* record);
EXPORT void threading_job_free(threading_job* job);

/* A detached job's end: nobody joins it, so the worker gives back what join would have. */
static void release_detached(threading_job* job)
{
	for (int index = 0; index < job->channel_count; ++index) {
		threading_channel_unref(job->channels[index]);
	}
	for (int index = 0; index < job->shared_count; ++index) {
		threading_shared_unref(job->shared[index]);
	}
	threading_job_free(job);
}

static void worker_main(threading_worker* worker)
{
	lua_State* L = NULL;
	threading_job* job = worker->job;
	worker->job = NULL;
	for (;;) {
		int state_failed = 0;
		if (L == NULL) {
			L = worker->api.newstate();
			if (L == NULL) {
				set_text(&job->error, &job->error_len, "could not create a Lua state", 28);
				state_failed = 1;
			} else {
				initialize_state(&worker->api, L);
			}
		}
		if (!state_failed) {
			execute_job(L, &worker->api, job);
		}
		MUTEX_LOCK(&pool_lock);
		ATOMIC_SET(&job->done, 1);
		COND_WAKE(&pool_done_cond);
		if (job->detached) {
			MUTEX_UNLOCK(&pool_lock);
			release_detached(job);
			MUTEX_LOCK(&pool_lock);
		}
		if (state_failed) {
			MUTEX_UNLOCK(&pool_lock);
			break;
		}
		if (pool_idle_count < pool_cap) {
			pool_idle_count++;
			worker->next_idle = pool_idle_head;
			pool_idle_head = worker;
			wait_for_job(worker);
			job = worker->job;
			if (job == NULL) {
				leave_idle_list(worker);
				MUTEX_UNLOCK(&pool_lock);
				break;
			}
			worker->job = NULL;
			MUTEX_UNLOCK(&pool_lock);
			continue;
		}
		MUTEX_UNLOCK(&pool_lock);
		break;
	}
	if (L != NULL) {
		worker->api.close(L);
	}
	COND_DESTROY(&worker->wake);
	free(worker);
	MUTEX_LOCK(&pool_lock);
	pool_worker_count--;
	MUTEX_UNLOCK(&pool_lock);
}

#ifdef _WIN32
static DWORD WINAPI worker_entry(LPVOID arg)
{
	worker_main((threading_worker*)arg);
	return 0;
}

#else
static void* worker_entry(void* arg)
{
	worker_main((threading_worker*)arg);
	return NULL;
}

#endif

/* A Lua state's FFI handle closes this library when the state is closed, and a worker may outlive
 * every state that loaded it. The worker closes its own state -- and with it its own handle --
 * before it returns through the code here, so the last close would unmap that code under it.
 * Linux and Android link with `-z nodelete`; Windows and macOS have no such flag, so the library
 * pins itself the first time it starts a thread. A copy linked into an executable pins the
 * executable, which changes nothing. */
static void pin_library(void)
{
#ifdef _WIN32
	static volatile LONG pinned = 0;
	if (InterlockedCompareExchange(&pinned, 1, 0) != 0) return;
	HMODULE module = NULL;
	GetModuleHandleExW(
		GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
		(LPCWSTR)(void*)&pin_library,
		&module
	);
#elif defined(__APPLE__)
	static int pinned = 0;
	if (__atomic_exchange_n(&pinned, 1, __ATOMIC_ACQ_REL) != 0) return;
	Dl_info info;
	if (dladdr((void*)&pin_library, &info) != 0 && info.dli_fname != NULL) {
		dlopen(info.dli_fname, RTLD_NOW | RTLD_NOLOAD | RTLD_NODELETE);
	}
#endif
}

EXPORT threading_job* threading_start(const threading_api* api, const void* runner, size_t runner_len, const void* input, size_t input_len)
{
	threading_job* job = (threading_job*)calloc(1, sizeof(threading_job));
	if (job == NULL) {
		return NULL;
	}
	job->api = *api;
	job->runner = copy_bytes(runner, runner_len);
	job->runner_len = runner_len;
	job->input = copy_bytes(input, input_len);
	job->input_len = input_len;
	if (job->runner == NULL || job->input == NULL) {
		free(job->runner);
		free(job->input);
		free(job);
		return NULL;
	}
	call_pool_once();
	MUTEX_LOCK(&pool_lock);
	if (pool_idle_head != NULL) {
		threading_worker* worker = pool_idle_head;
		pool_idle_head = worker->next_idle;
		pool_idle_count--;
		worker->next_idle = NULL;
		worker->job = job;
		COND_SIGNAL(&worker->wake);
		MUTEX_UNLOCK(&pool_lock);
		return job;
	}
	threading_worker* worker = (threading_worker*)calloc(1, sizeof(threading_worker));
	if (worker == NULL) {
		MUTEX_UNLOCK(&pool_lock);
		free(job->runner);
		free(job->input);
		free(job);
		return NULL;
	}
	pin_library();
	worker->job = job;
	worker->api = *api;
	int wake_failed = init_worker_wake(&worker->wake);
	int failed = wake_failed;
#ifdef _WIN32
	HANDLE thread = failed ? NULL : CreateThread(NULL, 0, worker_entry, worker, 0, NULL);
	if (thread == NULL) {
		failed = 1;
	} else {
		CloseHandle(thread);
	}
#else
	pthread_t thread;
	if (failed || pthread_create(&thread, NULL, worker_entry, worker) != 0) {
		failed = 1;
	} else {
		pthread_detach(thread);
	}
#endif

	if (failed) {
		if (!wake_failed) {
			COND_DESTROY(&worker->wake);
		}
		free(worker);
		MUTEX_UNLOCK(&pool_lock);
		free(job->runner);
		free(job->input);
		free(job);
		return NULL;
	}
	pool_worker_count++;
	MUTEX_UNLOCK(&pool_lock);
	return job;
}

/* Sets how long a worker that runs out of work from now on keeps its state. */
EXPORT void threading_idle_after(int milliseconds)
{
	call_pool_once();
	MUTEX_LOCK(&pool_lock);
	pool_idle_ms = milliseconds < 0 ? 0 : milliseconds;
	MUTEX_UNLOCK(&pool_lock);
}

EXPORT int threading_worker_count(void)
{
	call_pool_once();
	MUTEX_LOCK(&pool_lock);
	int count = pool_worker_count;
	MUTEX_UNLOCK(&pool_lock);
	return count;
}

#endif

EXPORT int threading_done(threading_job* job)
{
	return ATOMIC_LOAD(&job->done) != 0;
}

EXPORT void threading_join(threading_job* job)
{
#ifdef __EMSCRIPTEN__
	(void)job; /* As wait_locked. */
#else
	MUTEX_LOCK(&pool_lock);
	while (ATOMIC_LOAD(&job->done) == 0) {
		COND_WAIT(&pool_done_cond, &pool_lock);
	}
	MUTEX_UNLOCK(&pool_lock);
#endif
}

EXPORT void threading_job_free(threading_job* job)
{
	if (job == NULL) {
		return;
	}
	free(job->output);
	free(job->error);
	free(job->runner);
	free(job->input);
	free(job->channels);
	free(job->shared);
	free(job);
}

/* Lets go of a job nobody will join. 1: the worker frees it, and gives back the references in
 * `channels` and `shared`, when it finishes. 0: it had already finished, and the caller frees it
 * and gives them back itself, as join does. -1: no memory to keep the references in. The arrays are
 * copied; only this call and the worker's last step look at `detached`, both under pool_lock. */
EXPORT int threading_detach(threading_job* job, struct threading_channel* const* channels, int channel_count,
	struct threading_shared* const* shared, int shared_count)
{
	struct threading_channel** ownedChannels = NULL;
	struct threading_shared** ownedShared = NULL;
	if (channel_count > 0) {
		ownedChannels = (struct threading_channel**)malloc(sizeof(*ownedChannels) * (size_t)channel_count);
		if (ownedChannels == NULL) {
			return -1;
		}
		memcpy(ownedChannels, channels, sizeof(*ownedChannels) * (size_t)channel_count);
	}
	if (shared_count > 0) {
		ownedShared = (struct threading_shared**)malloc(sizeof(*ownedShared) * (size_t)shared_count);
		if (ownedShared == NULL) {
			free(ownedChannels);
			return -1;
		}
		memcpy(ownedShared, shared, sizeof(*ownedShared) * (size_t)shared_count);
	}
	MUTEX_LOCK(&pool_lock);
	if (ATOMIC_LOAD(&job->done) != 0) {
		MUTEX_UNLOCK(&pool_lock);
		free(ownedChannels);
		free(ownedShared);
		return 0;
	}
	job->channels = ownedChannels;
	job->channel_count = channel_count;
	job->shared = ownedShared;
	job->shared_count = shared_count;
	job->detached = 1;
	MUTEX_UNLOCK(&pool_lock);
	return 1;
}

static threading_channel* make_channel(size_t elem_size, int capacity)
{
	threading_channel* c = (threading_channel*)calloc(1, sizeof(threading_channel));
	if (c == NULL) {
		return NULL;
	}
	MUTEX_INIT(&c->lock);
	COND_INIT(&c->wake);
	c->refs = 1;
	if (capacity > 0) {
		if (elem_size == 0 || capacity < 0) {
			MUTEX_DESTROY(&c->lock);
			COND_DESTROY(&c->wake);
			free(c);
			return NULL;
		}
		c->slots = (unsigned char*)malloc((size_t)elem_size * (size_t)capacity);
		if (c->slots == NULL) {
			MUTEX_DESTROY(&c->lock);
			COND_DESTROY(&c->wake);
			free(c);
			return NULL;
		}
		c->elem_size = (int)elem_size;
		c->capacity = capacity;
	}
	return c;
}

EXPORT threading_channel* threading_channel_new(void)
{
	return make_channel(0, 0);
}

EXPORT threading_channel* threading_channel_new_typed(size_t elem_size, int capacity)
{
	return capacity < 1 ? NULL : make_channel(elem_size, capacity);
}

EXPORT void threading_channel_ref(threading_channel* c)
{
	ATOMIC_INC(&c->refs);
}

EXPORT void threading_channel_unref(threading_channel* c)
{
	if (ATOMIC_DEC(&c->refs) != 0) {
		return;
	}
	threading_message* m = c->head;
	while (m != NULL) {
		threading_message* next = m->next;
		free(m);
		m = next;
	}
	free(c->slots);
	MUTEX_DESTROY(&c->lock);
	COND_DESTROY(&c->wake);
	free(c);
}

#ifdef __EMSCRIPTEN__
static void close_apart(threading_channel* c);
#endif

EXPORT void threading_channel_close(threading_channel* c)
{
#ifdef __EMSCRIPTEN__
	if (c->link != 0) {
		close_apart(c);
	}
#endif
	MUTEX_LOCK(&c->lock);
	ATOMIC_SET(&c->closed, 1);
	COND_WAKE(&c->wake);
	MUTEX_UNLOCK(&c->lock);
}

#ifdef __EMSCRIPTEN__
static int push_apart(threading_channel* c, const void* data, size_t len);
static int threading_push_here(threading_channel* c, const void* data, size_t len);

EXPORT int threading_channel_push(threading_channel* c, const void* data, size_t len)
{
	return c->link != 0 ? push_apart(c, data, len) : threading_push_here(c, data, len);
}

static int threading_push_here(threading_channel* c, const void* data, size_t len)
#else
EXPORT int threading_channel_push(threading_channel* c, const void* data, size_t len)
#endif
{
	threading_message* m = (threading_message*)malloc(sizeof(threading_message) + len);
	if (m == NULL) {
		return 1;
	}
	m->next = NULL;
	m->len = len;
	m->bytes = (char*)(m + 1);
	if (len > 0) {
		memcpy(m->bytes, data, len);
	}
	MUTEX_LOCK(&c->lock);
	if (c->closed) {
		MUTEX_UNLOCK(&c->lock);
		free(m);
		return 1;
	}
	int was_empty = c->count == 0;
	if (c->tail != NULL) {
		c->tail->next = m;
	} else {
		c->head = m;
	}
	c->tail = m;
	c->count++;
	if (was_empty) {
		ATOMIC_SET(&c->pending, 1);
	}
	if (c->waiters > 0) {
		COND_SIGNAL(&c->wake);
	}
	MUTEX_UNLOCK(&c->lock);
	return 0;
}

EXPORT threading_message* threading_channel_pop(threading_channel* c)
{
	MUTEX_LOCK(&c->lock);
	threading_message* m = c->head;
	if (m != NULL) {
		c->head = m->next;
		if (c->head == NULL) {
			c->tail = NULL;
			ATOMIC_SET(&c->pending, 0);
		}
		c->count--;
	}
	MUTEX_UNLOCK(&c->lock);
	return m;
}

EXPORT threading_message* threading_channel_pop_wait(threading_channel* c, long long ms)
{
	MUTEX_LOCK(&c->lock);
	wait_locked(c, ms);
	threading_message* m = c->head;
	if (m != NULL) {
		c->head = m->next;
		if (c->head == NULL) {
			c->tail = NULL;
			ATOMIC_SET(&c->pending, 0);
		}
		c->count--;
	}
	MUTEX_UNLOCK(&c->lock);
	return m;
}

static int ring_reserve(threading_channel* c)
{
	MUTEX_LOCK(&c->lock);
	while (!c->closed && c->count == c->capacity) {
		c->waiters++;
		COND_WAIT(&c->wake, &c->lock);
		c->waiters--;
	}
	if (c->closed) {
		MUTEX_UNLOCK(&c->lock);
		return 0;
	}
	return 1;
}

static void ring_commit_locked(threading_channel* c)
{
	int was_empty = c->count == 0;
	c->tail_index = c->tail_index + 1 == c->capacity ? 0 : c->tail_index + 1;
	c->count++;
	if (was_empty) {
		ATOMIC_SET(&c->pending, 1);
	}
	if (c->waiters > 0) {
		COND_SIGNAL(&c->wake);
	}
	MUTEX_UNLOCK(&c->lock);
}

EXPORT int threading_channel_push_slot(threading_channel* c, const void* data)
{
	if (!ring_reserve(c)) {
		return 1;
	}
	memcpy(c->slots + (size_t)c->tail_index * (size_t)c->elem_size, data, (size_t)c->elem_size);
	ring_commit_locked(c);
	return 0;
}

EXPORT int threading_channel_push_string(threading_channel* c, const char* data, size_t len)
{
	if (len > (size_t)c->elem_size - sizeof(size_t)) {
		return 2;
	}
	if (!ring_reserve(c)) {
		return 1;
	}
	unsigned char* slot = c->slots + (size_t)c->tail_index * (size_t)c->elem_size;
	memcpy(slot, &len, sizeof(size_t));
	if (len > 0) {
		memcpy(slot + sizeof(size_t), data, len);
	}
	ring_commit_locked(c);
	return 0;
}

EXPORT int threading_channel_pop_slot(threading_channel* c, void* out)
{
	MUTEX_LOCK(&c->lock);
	if (c->count == 0) {
		MUTEX_UNLOCK(&c->lock);
		return 0;
	}
	memcpy(out, c->slots + (size_t)c->head_index * (size_t)c->elem_size, (size_t)c->elem_size);
	c->head_index = c->head_index + 1 == c->capacity ? 0 : c->head_index + 1;
	c->count--;
	if (c->count == 0) {
		ATOMIC_SET(&c->pending, 0);
	}
	if (c->waiters > 0) {
		COND_SIGNAL(&c->wake);
	}
	MUTEX_UNLOCK(&c->lock);
	return 1;
}

EXPORT int threading_channel_pop_wait_slot(threading_channel* c, void* out, long long ms)
{
	MUTEX_LOCK(&c->lock);
	wait_locked(c, ms);
	if (c->count == 0) {
		MUTEX_UNLOCK(&c->lock);
		return 0;
	}
	memcpy(out, c->slots + (size_t)c->head_index * (size_t)c->elem_size, (size_t)c->elem_size);
	c->head_index = c->head_index + 1 == c->capacity ? 0 : c->head_index + 1;
	c->count--;
	if (c->count == 0) {
		ATOMIC_SET(&c->pending, 0);
	}
	if (c->waiters > 0) {
		COND_SIGNAL(&c->wake);
	}
	MUTEX_UNLOCK(&c->lock);
	return 1;
}

EXPORT int threading_channel_push_many(threading_channel* c, const void* data, int count)
{
	const unsigned char* source = (const unsigned char*)data;
	size_t elem = (size_t)c->elem_size;
	int pushed = 0;
	while (pushed < count) {
		MUTEX_LOCK(&c->lock);
#ifdef __EMSCRIPTEN__
		/* The Lua side comes back with the rest. */
		if (c->count == c->capacity) {
			break;
		}
#endif
		while (!c->closed && c->count == c->capacity) {
			c->waiters++;
			COND_WAIT(&c->wake, &c->lock);
			c->waiters--;
		}
		if (c->closed) {
			MUTEX_UNLOCK(&c->lock);
			break;
		}
		int room = c->capacity - c->count;
		int take = count - pushed;
		if (take > room) {
			take = room;
		}
		int first = c->tail_index;
		int run = c->capacity - first;
		if (run > take) {
			run = take;
		}
		memcpy(c->slots + (size_t)first * elem, source, (size_t)run * elem);
		if (take > run) {
			memcpy(c->slots, source + (size_t)run * elem, (size_t)(take - run) * elem);
		}
		int was_empty = c->count == 0;
		c->tail_index = (first + take) % c->capacity;
		c->count += take;
		if (was_empty) {
			ATOMIC_SET(&c->pending, 1);
		}
		int signals = c->waiters < take ? c->waiters : take;
		while (signals-- > 0) {
			COND_SIGNAL(&c->wake);
		}
		MUTEX_UNLOCK(&c->lock);
		pushed += take;
		source += (size_t)take * elem;
	}
	return pushed;
}

#ifdef __EMSCRIPTEN__
/* As many of them as there is room for, without the first ones. */
EXPORT int threading_channel_push_rest(threading_channel* c, const void* data, int from, int count)
{
	return threading_channel_push_many(c, (const unsigned char*)data + (size_t)from * (size_t)c->elem_size, count - from);
}

#endif
EXPORT int threading_channel_pop_many(threading_channel* c, void* out, int max)
{
	unsigned char* target = (unsigned char*)out;
	size_t elem = (size_t)c->elem_size;
	MUTEX_LOCK(&c->lock);
	int take = c->count;
	if (take > max) {
		take = max;
	}
	if (take > 0) {
		int first = c->head_index;
		int run = c->capacity - first;
		if (run > take) {
			run = take;
		}
		memcpy(target, c->slots + (size_t)first * elem, (size_t)run * elem);
		if (take > run) {
			memcpy(target + (size_t)run * elem, c->slots, (size_t)(take - run) * elem);
		}
		c->head_index = (first + take) % c->capacity;
		c->count -= take;
		if (c->count == 0) {
			ATOMIC_SET(&c->pending, 0);
		}
		int signals = c->waiters < take ? c->waiters : take;
		while (signals-- > 0) {
			COND_SIGNAL(&c->wake);
		}
	}
	MUTEX_UNLOCK(&c->lock);
	return take;
}

EXPORT threading_message* threading_channel_drain(threading_channel* c, int* count)
{
	MUTEX_LOCK(&c->lock);
	threading_message* head = c->head;
	*count = c->count;
	c->head = c->tail = NULL;
	c->count = 0;
	ATOMIC_SET(&c->pending, 0);
	MUTEX_UNLOCK(&c->lock);
	return head;
}

EXPORT void threading_message_free(threading_message* m)
{
	free(m);
}

EXPORT int threading_channel_wait(threading_channel* c, long long ms)
{
	MUTEX_LOCK(&c->lock);
	wait_locked(c, ms);
	int available = c->count > 0;
	MUTEX_UNLOCK(&c->lock);
	return available;
}

EXPORT int threading_channel_count(threading_channel* c)
{
	MUTEX_LOCK(&c->lock);
	int count = c->count;
	MUTEX_UNLOCK(&c->lock);
	return count;
}

EXPORT threading_owner* threading_owner_new(void)
{
	threading_owner* owner = (threading_owner*)calloc(1, sizeof(threading_owner));
	if (owner == NULL) {
		return NULL;
	}
	MUTEX_INIT(&owner->lock);
	return owner;
}

EXPORT void threading_owner_free(threading_owner* owner)
{
	if (owner == NULL) {
		return;
	}
	if (ATOMIC_LOAD(&owner->live) != 0) {
		return;
	}
	threading_shared* record = owner->zero_head;
	while (record != NULL) {
		threading_shared* next = record->next_zero;
		free(record);
		record = next;
	}
	MUTEX_DESTROY(&owner->lock);
	free(owner);
}

EXPORT threading_shared* threading_shared_new(threading_owner* owner, void* data, size_t size)
{
	threading_shared* record = (threading_shared*)calloc(1, sizeof(threading_shared));
	if (record == NULL) {
		return NULL;
	}
	record->data = data;
	record->size = size;
	record->refs = 1;
	record->owner = owner;
	ATOMIC_INC(&owner->live);
	return record;
}

EXPORT void threading_shared_ref(threading_shared* record)
{
	ATOMIC_INC(&record->refs);
}

EXPORT void threading_shared_unref(threading_shared* record)
{
	if (ATOMIC_DEC(&record->refs) != 0) {
		return;
	}
	threading_owner* owner = record->owner;
	MUTEX_LOCK(&owner->lock);
	record->next_zero = owner->zero_head;
	owner->zero_head = record;
	ATOMIC_SET(&owner->has_zero, 1);
	MUTEX_UNLOCK(&owner->lock);
}

EXPORT threading_shared* threading_shared_collect(threading_owner* owner)
{
	if (ATOMIC_LOAD(&owner->has_zero) == 0) {
		return NULL;
	}
	MUTEX_LOCK(&owner->lock);
	threading_shared* list = owner->zero_head;
	owner->zero_head = NULL;
	ATOMIC_SET(&owner->has_zero, 0);
	MUTEX_UNLOCK(&owner->lock);
	return list;
}

EXPORT threading_shared* threading_shared_next(threading_shared* record)
{
	return record->next_zero;
}

EXPORT void threading_shared_free(threading_shared* record)
{
	if (record == NULL) {
		return;
	}
	threading_owner* owner = record->owner;
	free(record);
	if (owner != NULL) {
		ATOMIC_DEC(&owner->live);
	}
}

EXPORT void* threading_shared_data(threading_shared* record)
{
	return record->data;
}

EXPORT size_t threading_shared_size(threading_shared* record)
{
	return record->size;
}

EXPORT void threading_sleep(unsigned int milliseconds)
{
#ifdef _WIN32
	Sleep(milliseconds);
#else
	struct timespec wait = {
		(time_t)(milliseconds / 1000),
		(long)(milliseconds % 1000) * 1000000L,
	};
	while (nanosleep(&wait, &wait) != 0 && errno == EINTR) {
	}
#endif

}

#ifdef __EMSCRIPTEN__
/* Apart.
 *
 * A thread that shares nothing but channels can run in another instance of the program, on a real
 * thread of the browser: a worker. Each end of such a channel is a channel of its own, which only the
 * other end pushes into. A message between instances is its kind, the link it is about, and bytes.
 * There the first message starts the job as a thread like any other. */
extern __attribute__((weak)) void web_send(int instance, const void* data, int size);
extern __attribute__((weak)) const char* web_receive(int instance, int* size);
extern __attribute__((weak)) void web_worker_end(int instance);

enum { APART_START, APART_PUSH, APART_CLOSE, APART_OUTPUT, APART_ERROR };

static threading_channel* links;
static threading_job* apart_jobs;
static int last_link;

static void send_apart(int instance, int kind, int link, const void* data, size_t len)
{
	int* message = (int*)malloc(8 + len);
	if (message == NULL) {
		return;
	}
	message[0] = kind;
	message[1] = link;
	if (len > 0) {
		memcpy(message + 2, data, len);
	}
	web_send(instance, message, (int)(8 + len));
	free(message);
}

static int push_apart(threading_channel* c, const void* data, size_t len)
{
	if (c->closed) {
		return 1;
	}
	send_apart(c->instance, APART_PUSH, c->link, data, len);
	return 0;
}

static void close_apart(threading_channel* c)
{
	if (!c->closed) {
		send_apart(c->instance, APART_CLOSE, c->link, NULL, 0);
	}
}

/* The end of a link here. It is made by whoever needs it first: messages may come before the thread
 * that reads them has begun. The list holds a reference. */
EXPORT threading_channel* threading_linked(int instance, int link)
{
	for (threading_channel* c = links; c != NULL; c = c->next_link) {
		if (c->link == link && c->instance == instance) {
			return c;
		}
	}
	threading_channel* c = make_channel(0, 0);
	if (c != NULL) {
		c->link = link;
		c->instance = instance;
		c->next_link = links;
		links = c;
	}
	return c;
}

EXPORT int threading_is_linked(const threading_channel* c)
{
	return c->link != 0;
}

/* Turns a channel into one end of a link, for a thread that is about to be started. */
EXPORT int threading_link(threading_channel* c, int instance)
{
	if (c->link != 0 || c->slots != NULL || c->count > 0) {
		return 0;
	}
	c->link = ++last_link;
	c->instance = instance;
	c->next_link = links;
	links = c;
	c->refs++;
	return c->link;
}

EXPORT threading_job* threading_start_apart(int instance, const void* runner, size_t runner_len, const void* input, size_t input_len)
{
	threading_job* job = (threading_job*)calloc(1, sizeof(threading_job));
	if (job == NULL) {
		return NULL;
	}
	job->instance = instance;
	job->next_apart = apart_jobs;
	apart_jobs = job;
	char* start = (char*)malloc(runner_len + input_len + 1);
	if (start != NULL) {
		memcpy(start, runner, runner_len);
		memcpy(start + runner_len, input, input_len);
		send_apart(instance, APART_START, (int)runner_len, start, runner_len + input_len);
		free(start);
	}
	return job;
}

static int threading_push_here(threading_channel* c, const void* data, size_t len);

/* Its channels have no other end any more. */
static void end_apart(int instance)
{
	threading_channel** link = &links;
	while (*link != NULL) {
		threading_channel* c = *link;
		if (c->instance == instance) {
			*link = c->next_link;
			c->closed = 1;
			threading_channel_unref(c);
		} else {
			link = &c->next_link;
		}
	}
	web_worker_end(instance);
}

static void finish_apart(threading_job* job, int kind, const char* data, size_t len)
{
	threading_job** link = &apart_jobs;
	while (*link != job) {
		link = &(*link)->next_apart;
	}
	*link = job->next_apart;
	if (kind == APART_OUTPUT) {
		set_text(&job->output, &job->output_len, data, len);
	} else {
		set_text(&job->error, &job->error_len, data, len);
	}
	end_apart(job->instance);
	job->done = 1;
	if (job->detached) {
		release_detached(job);
	}
}

static threading_job* receive_from(int instance, threading_job* job)
{
	int size = 0;
	const char* data;
	while ((data = web_receive(instance, &size)) != NULL) {
		if (size < 8) {
			continue;
		}
		int kind = ((const int*)data)[0], link = ((const int*)data)[1];
		size_t len = (size_t)size - 8;
		data += 8;
		if (kind == APART_START) {
			job = threading_start(NULL, data, (size_t)link, data + link, len - (size_t)link);
		} else if (kind == APART_PUSH || kind == APART_CLOSE) {
			threading_channel* c = threading_linked(instance, link);
			if (c != NULL && kind == APART_PUSH) {
				threading_push_here(c, data, len);
			} else if (c != NULL) {
				c->closed = 1;
			}
		} else {
			finish_apart(job, kind, data, len);
			return NULL;
		}
	}
	if (size == -2) {
		finish_apart(job, APART_ERROR, "the worker has ended", 20);
	}
	return job;
}

/* What the jobs which run apart have sent. */
EXPORT void threading_receive(void)
{
	threading_job* next;
	for (threading_job* job = apart_jobs; job != NULL; job = next) {
		next = job->next_apart;
		receive_from(job->instance, job);
	}
}

/* The same for such a job itself, with the turns of its threads. 0 when it has ended. */
EXPORT int threading_serve(void)
{
	static threading_job* job;
	job = receive_from(0, job);
	threading_run(20);
	if (job == NULL || !job->done) {
		return 1;
	}
	if (job->error_len > 0) {
		send_apart(0, APART_ERROR, 0, job->error, job->error_len);
	} else {
		send_apart(0, APART_OUTPUT, 0, job->output, job->output_len);
	}
	return 0;
}
#endif
