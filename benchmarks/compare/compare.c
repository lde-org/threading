/* pthreads side of the threading comparison; compare.lua mirrors these workloads. */
#define _POSIX_C_SOURCE 200809L

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define PRIME_LIMIT 5000000
#define TASK_COUNT 100000
#define TASK_ROUNDS 100
#define MESSAGE_INT_COUNT 1000000
#define MESSAGE_STRING_COUNT 200000
#define MESSAGE_STRING_LENGTH 16
#define SPAWN_COUNT 2000
#define LARGE_BYTES (16 * 1024 * 1024)
#define LARGE_COUNT (LARGE_BYTES / 8)
#define MAX_THREADS 64

typedef struct {
	double seconds;
	int64_t value;
} Outcome;

static double now(void)
{
	struct timespec spec;
	clock_gettime(CLOCK_MONOTONIC, &spec);
	return (double)spec.tv_sec + (double)spec.tv_nsec * 1e-9;
}

static void thread_create(pthread_t* thread, void* (*entry)(void*), void* argument)
{
	int code = pthread_create(thread, NULL, entry, argument);
	if (code != 0) {
		fprintf(stderr, "pthread_create: %s\n", strerror(code));
		exit(1);
	}
}

/* ── 1. CPU-bound prime counting ─────────────────────────────────────────────── */

static int is_prime(int n)
{
	if (n < 2) {
		return 0;
	}
	if (n % 2 == 0) {
		return n == 2;
	}
	for (int d = 3; d * d <= n; d += 2) {
		if (n % d == 0) {
			return 0;
		}
	}
	return 1;
}

static int64_t count_primes(int low, int high)
{
	int64_t count = 0;
	for (int n = low; n < high; n++) {
		if (is_prime(n)) {
			count++;
		}
	}
	return count;
}

typedef struct {
	int low;
	int high;
	int64_t result;
} prime_args;

static void* prime_worker(void* argument)
{
	prime_args* args = argument;
	args->result = count_primes(args->low, args->high);
	return NULL;
}

static Outcome run_primes(int threads)
{
	pthread_t thread_ids[MAX_THREADS];
	prime_args args[MAX_THREADS];
	double started = now();
	for (int index = 0; index < threads; index++) {
		int low = PRIME_LIMIT * index / threads;
		int high = PRIME_LIMIT * (index + 1) / threads;
		if (low < 2) {
			low = 2;
		}
		args[index].low = low;
		args[index].high = high;
		args[index].result = 0;
		thread_create(&thread_ids[index], prime_worker, &args[index]);
	}
	int64_t total = 0;
	for (int index = 0; index < threads; index++) {
		pthread_join(thread_ids[index], NULL);
		total += args[index].result;
	}
	return (Outcome){now() - started, total};
}

/* ── 2. Fine-grained tasks ───────────────────────────────────────────────────── */

static int64_t tiny_task(int64_t seed)
{
	int64_t total = 0;
	for (int64_t i = 1; i <= TASK_ROUNDS; i++) {
		total += i * i + seed;
	}
	return total;
}

typedef struct {
	pthread_mutex_t mutex;
	pthread_cond_t cond;
	int* jobs;
	int head;
	int tail;
	int closed;
} task_queue;

static void task_queue_init(task_queue* queue)
{
	queue->jobs = malloc((size_t)TASK_COUNT * sizeof(int));
	if (queue->jobs == NULL) {
		fprintf(stderr, "out of memory\n");
		exit(1);
	}
	queue->head = 0;
	queue->tail = 0;
	queue->closed = 0;
	pthread_mutex_init(&queue->mutex, NULL);
	pthread_cond_init(&queue->cond, NULL);
}

static void task_queue_destroy(task_queue* queue)
{
	pthread_mutex_destroy(&queue->mutex);
	pthread_cond_destroy(&queue->cond);
	free(queue->jobs);
}

static void task_queue_push(task_queue* queue, int seed)
{
	pthread_mutex_lock(&queue->mutex);
	queue->jobs[queue->tail] = seed;
	queue->tail++;
	pthread_cond_signal(&queue->cond);
	pthread_mutex_unlock(&queue->mutex);
}

static int task_queue_pop(task_queue* queue)
{
	pthread_mutex_lock(&queue->mutex);
	while (queue->head == queue->tail && !queue->closed) {
		pthread_cond_wait(&queue->cond, &queue->mutex);
	}
	int seed = -1;
	if (queue->head < queue->tail) {
		seed = queue->jobs[queue->head];
		queue->head++;
	}
	pthread_mutex_unlock(&queue->mutex);
	return seed;
}

static void task_queue_close(task_queue* queue)
{
	pthread_mutex_lock(&queue->mutex);
	queue->closed = 1;
	pthread_cond_broadcast(&queue->cond);
	pthread_mutex_unlock(&queue->mutex);
}

typedef struct {
	task_queue* queue;
	int64_t sum;
} task_worker_args;

static void* task_worker(void* argument)
{
	task_worker_args* args = argument;
	int64_t sum = 0;
	for (;;) {
		int seed = task_queue_pop(args->queue);
		if (seed < 0) {
			break;
		}
		sum += tiny_task(seed);
	}
	args->sum = sum;
	return NULL;
}

static Outcome run_fine_tasks_pool(int threads)
{
	double started = now();
	task_queue queue;
	task_queue_init(&queue);
	pthread_t thread_ids[MAX_THREADS];
	task_worker_args args[MAX_THREADS];
	for (int index = 0; index < threads; index++) {
		args[index].queue = &queue;
		args[index].sum = 0;
		thread_create(&thread_ids[index], task_worker, &args[index]);
	}
	for (int seed = 0; seed < TASK_COUNT; seed++) {
		task_queue_push(&queue, seed);
	}
	task_queue_close(&queue);
	int64_t total = 0;
	for (int index = 0; index < threads; index++) {
		pthread_join(thread_ids[index], NULL);
		total += args[index].sum;
	}
	task_queue_destroy(&queue);
	return (Outcome){now() - started, total};
}

typedef struct {
	int first;
	int last;
} chunk_job;

typedef struct {
	pthread_mutex_t mutex;
	pthread_cond_t cond;
	pthread_cond_t done_cond;
	chunk_job* jobs;
	int count;
	int next;
	int started;
	int remaining;
} chunk_queue;

typedef struct {
	chunk_queue* queue;
	int64_t sum;
} chunk_worker_args;

static int64_t tiny_task_volatile(int64_t seed)
{
	volatile int64_t total = 0;
	for (int64_t i = 1; i <= TASK_ROUNDS; i++) {
		total += i * i + seed;
	}
	return total;
}

static void* chunk_worker(void* argument)
{
	chunk_worker_args* args = argument;
	int64_t sum = 0;
	chunk_queue* queue = args->queue;
	pthread_mutex_lock(&queue->mutex);
	while (!queue->started) {
		pthread_cond_wait(&queue->cond, &queue->mutex);
	}
	pthread_mutex_unlock(&queue->mutex);
	for (;;) {
		pthread_mutex_lock(&queue->mutex);
		if (queue->next >= queue->count) {
			pthread_mutex_unlock(&queue->mutex);
			break;
		}
		chunk_job job = queue->jobs[queue->next++];
		pthread_mutex_unlock(&queue->mutex);
		for (int seed = job.first; seed <= job.last; seed++) {
			sum += tiny_task_volatile(seed);
		}
	}
	args->sum = sum;
	pthread_mutex_lock(&queue->mutex);
	queue->remaining--;
	if (queue->remaining == 0) {
		pthread_cond_signal(&queue->done_cond);
	}
	pthread_mutex_unlock(&queue->mutex);
	return NULL;
}

static Outcome run_fine_tasks_pool_map(int threads)
{
	int chunk = TASK_COUNT / (threads * 2);
	if (chunk < 1) {
		chunk = 1;
	}
	int chunks = (TASK_COUNT + chunk - 1) / chunk;
	chunk_queue queue;
	queue.jobs = malloc((size_t)chunks * sizeof(chunk_job));
	if (queue.jobs == NULL) {
		fprintf(stderr, "out of memory\n");
		exit(1);
	}
	queue.count = chunks;
	queue.next = 0;
	queue.started = 0;
	queue.remaining = threads;
	pthread_mutex_init(&queue.mutex, NULL);
	pthread_cond_init(&queue.cond, NULL);
	pthread_cond_init(&queue.done_cond, NULL);
	for (int index = 0; index < chunks; index++) {
		queue.jobs[index].first = index * chunk;
		queue.jobs[index].last = (index + 1) * chunk - 1;
		if (queue.jobs[index].last >= TASK_COUNT) {
			queue.jobs[index].last = TASK_COUNT - 1;
		}
	}
	pthread_t thread_ids[MAX_THREADS];
	chunk_worker_args args[MAX_THREADS];
	for (int index = 0; index < threads; index++) {
		args[index].queue = &queue;
		args[index].sum = 0;
		thread_create(&thread_ids[index], chunk_worker, &args[index]);
	}
	double started = now();
	pthread_mutex_lock(&queue.mutex);
	queue.started = 1;
	pthread_cond_broadcast(&queue.cond);
	while (queue.remaining > 0) {
		pthread_cond_wait(&queue.done_cond, &queue.mutex);
	}
	pthread_mutex_unlock(&queue.mutex);
	double elapsed = now() - started;
	int64_t total = 0;
	for (int index = 0; index < threads; index++) {
		pthread_join(thread_ids[index], NULL);
		total += args[index].sum;
	}
	pthread_mutex_destroy(&queue.mutex);
	pthread_cond_destroy(&queue.cond);
	pthread_cond_destroy(&queue.done_cond);
	free(queue.jobs);
	return (Outcome){elapsed, total};
}

/* ── 3. Message passing ──────────────────────────────────────────────────────── */

typedef struct {
	pthread_mutex_t mutex;
	pthread_cond_t cond;
	unsigned char* items;
	size_t item_size;
	size_t head;
	size_t tail;
} message_queue;

static void message_queue_init(message_queue* queue, size_t capacity, size_t item_size)
{
	queue->items = malloc(capacity * item_size);
	if (queue->items == NULL) {
		fprintf(stderr, "out of memory\n");
		exit(1);
	}
	queue->item_size = item_size;
	queue->head = 0;
	queue->tail = 0;
	pthread_mutex_init(&queue->mutex, NULL);
	pthread_cond_init(&queue->cond, NULL);
}

static void message_queue_destroy(message_queue* queue)
{
	pthread_mutex_destroy(&queue->mutex);
	pthread_cond_destroy(&queue->cond);
	free(queue->items);
}

static void message_queue_push(message_queue* queue, const void* item)
{
	pthread_mutex_lock(&queue->mutex);
	memcpy(queue->items + queue->tail * queue->item_size, item, queue->item_size);
	queue->tail++;
	pthread_cond_signal(&queue->cond);
	pthread_mutex_unlock(&queue->mutex);
}

static void message_queue_pop(message_queue* queue, void* item)
{
	pthread_mutex_lock(&queue->mutex);
	while (queue->head == queue->tail) {
		pthread_cond_wait(&queue->cond, &queue->mutex);
	}
	memcpy(item, queue->items + queue->head * queue->item_size, queue->item_size);
	queue->head++;
	pthread_mutex_unlock(&queue->mutex);
}

typedef struct {
	message_queue* queue;
	int64_t start;
	int64_t end;
} message_producer_args;

static void* int_producer(void* argument)
{
	message_producer_args* args = argument;
	for (int64_t value = args->start + 1; value <= args->end; value++) {
		message_queue_push(args->queue, &value);
	}
	return NULL;
}

static void* string_producer(void* argument)
{
	message_producer_args* args = argument;
	for (int64_t index = args->start + 1; index <= args->end; index++) {
		char text[MESSAGE_STRING_LENGTH + 1];
		snprintf(text, sizeof(text), "item%012d", (int)index);
		message_queue_push(args->queue, text);
	}
	return NULL;
}

static Outcome run_messages_int(int threads)
{
	double started = now();
	message_queue queue;
	message_queue_init(&queue, MESSAGE_INT_COUNT, sizeof(int64_t));
	pthread_t thread_ids[MAX_THREADS];
	message_producer_args args[MAX_THREADS];
	for (int index = 0; index < threads; index++) {
		args[index].queue = &queue;
		args[index].start = MESSAGE_INT_COUNT * index / threads;
		args[index].end = MESSAGE_INT_COUNT * (index + 1) / threads;
		thread_create(&thread_ids[index], int_producer, &args[index]);
	}
	int64_t checksum = 0;
	for (int64_t received = 0; received < MESSAGE_INT_COUNT; received++) {
		int64_t value = 0;
		message_queue_pop(&queue, &value);
		checksum += value;
	}
	for (int index = 0; index < threads; index++) {
		pthread_join(thread_ids[index], NULL);
	}
	message_queue_destroy(&queue);
	return (Outcome){now() - started, checksum};
}

static Outcome run_messages_string(int threads)
{
	double started = now();
	message_queue queue;
	message_queue_init(&queue, MESSAGE_STRING_COUNT, MESSAGE_STRING_LENGTH);
	pthread_t thread_ids[MAX_THREADS];
	message_producer_args args[MAX_THREADS];
	for (int index = 0; index < threads; index++) {
		args[index].queue = &queue;
		args[index].start = MESSAGE_STRING_COUNT * index / threads;
		args[index].end = MESSAGE_STRING_COUNT * (index + 1) / threads;
		thread_create(&thread_ids[index], string_producer, &args[index]);
	}
	int64_t checksum = 0;
	for (int64_t received = 0; received < MESSAGE_STRING_COUNT; received++) {
		char text[MESSAGE_STRING_LENGTH];
		message_queue_pop(&queue, text);
		for (int byte = 0; byte < MESSAGE_STRING_LENGTH; byte++) {
			checksum += (unsigned char)text[byte];
		}
	}
	for (int index = 0; index < threads; index++) {
		pthread_join(thread_ids[index], NULL);
	}
	message_queue_destroy(&queue);
	return (Outcome){now() - started, checksum};
}

#define INT_BATCH 1024

typedef struct {
	pthread_mutex_t mutex;
	pthread_cond_t cond;
	pthread_cond_t start_cond;
	int64_t* items;
	int head;
	int tail;
	int started;
} batch_queue;

typedef struct {
	batch_queue* queue;
	int64_t start;
	int64_t end;
} batch_worker_args;

static void* batch_producer(void* argument)
{
	batch_worker_args* args = argument;
	int64_t batch[INT_BATCH];
	pthread_mutex_lock(&args->queue->mutex);
	while (!args->queue->started) {
		pthread_cond_wait(&args->queue->start_cond, &args->queue->mutex);
	}
	pthread_mutex_unlock(&args->queue->mutex);
	int64_t value = args->start + 1;
	while (value <= args->end) {
		int count = INT_BATCH;
		if (value + count - 1 > args->end) {
			count = (int)(args->end - value + 1);
		}
		for (int item = 0; item < count; item++) {
			batch[item] = value + item;
		}
		pthread_mutex_lock(&args->queue->mutex);
		memcpy(args->queue->items + args->queue->tail, batch, (size_t)count * sizeof(int64_t));
		args->queue->tail += count;
		pthread_cond_signal(&args->queue->cond);
		pthread_mutex_unlock(&args->queue->mutex);
		value += count;
	}
	return NULL;
}

static Outcome run_messages_int_batch(int threads)
{
	batch_queue queue;
	queue.items = malloc((size_t)MESSAGE_INT_COUNT * sizeof(int64_t));
	if (queue.items == NULL) {
		fprintf(stderr, "out of memory\n");
		exit(1);
	}
	queue.head = 0;
	queue.tail = 0;
	queue.started = 0;
	pthread_mutex_init(&queue.mutex, NULL);
	pthread_cond_init(&queue.cond, NULL);
	pthread_cond_init(&queue.start_cond, NULL);
	pthread_t thread_ids[MAX_THREADS];
	batch_worker_args args[MAX_THREADS];
	for (int index = 0; index < threads; index++) {
		args[index].queue = &queue;
		args[index].start = MESSAGE_INT_COUNT * index / threads;
		args[index].end = MESSAGE_INT_COUNT * (index + 1) / threads;
		thread_create(&thread_ids[index], batch_producer, &args[index]);
	}
	double started = now();
	pthread_mutex_lock(&queue.mutex);
	queue.started = 1;
	pthread_cond_broadcast(&queue.start_cond);
	pthread_mutex_unlock(&queue.mutex);
	int64_t checksum = 0;
	int64_t received = 0;
	int64_t batch[INT_BATCH];
	while (received < MESSAGE_INT_COUNT) {
		pthread_mutex_lock(&queue.mutex);
		while (queue.head == queue.tail) {
			pthread_cond_wait(&queue.cond, &queue.mutex);
		}
		int count = queue.tail - queue.head;
		if (count > INT_BATCH) {
			count = INT_BATCH;
		}
		memcpy(batch, queue.items + queue.head, (size_t)count * sizeof(int64_t));
		queue.head += count;
		pthread_mutex_unlock(&queue.mutex);
		for (int item = 0; item < count; item++) {
			checksum += batch[item];
		}
		received += count;
	}
	for (int index = 0; index < threads; index++) {
		pthread_join(thread_ids[index], NULL);
	}
	pthread_mutex_destroy(&queue.mutex);
	pthread_cond_destroy(&queue.cond);
	pthread_cond_destroy(&queue.start_cond);
	free(queue.items);
	return (Outcome){now() - started, checksum};
}

/* ── 4. Spawn latency ────────────────────────────────────────────────────────── */

static void* empty_worker(void* argument)
{
	(void)argument;
	return NULL;
}

static Outcome run_spawn_latency(int threads)
{
	pthread_t thread_ids[MAX_THREADS];
	double started = now();
	int64_t total = 0;
	for (int batch = 0; batch < SPAWN_COUNT / threads; batch++) {
		for (int index = 0; index < threads; index++) {
			thread_create(&thread_ids[index], empty_worker, NULL);
		}
		for (int index = 0; index < threads; index++) {
			pthread_join(thread_ids[index], NULL);
			total++;
		}
	}
	return (Outcome){now() - started, total};
}

/* ── 5. Shared data / large input ────────────────────────────────────────────── */

typedef struct {
	const double* data;
	int64_t low;
	int64_t high;
	double sum;
} large_args;

static void* large_worker(void* argument)
{
	large_args* args = argument;
	double sum = 0.0;
	for (int64_t index = args->low; index < args->high; index++) {
		sum += args->data[index];
	}
	args->sum = sum;
	return NULL;
}

static Outcome run_large(int threads)
{
	double* data = malloc(LARGE_BYTES);
	if (data == NULL) {
		fprintf(stderr, "out of memory\n");
		exit(1);
	}
	for (int64_t index = 0; index < LARGE_COUNT; index++) {
		data[index] = (double)index;
	}
	pthread_t thread_ids[MAX_THREADS];
	large_args args[MAX_THREADS];
	double started = now();
	for (int index = 0; index < threads; index++) {
		args[index].data = data;
		args[index].low = LARGE_COUNT * index / threads;
		args[index].high = LARGE_COUNT * (index + 1) / threads;
		args[index].sum = 0.0;
		thread_create(&thread_ids[index], large_worker, &args[index]);
	}
	double total = 0.0;
	for (int index = 0; index < threads; index++) {
		pthread_join(thread_ids[index], NULL);
		total += args[index].sum;
	}
	double elapsed = now() - started;
	free(data);
	return (Outcome){elapsed, (int64_t)total};
}

int main(int argc, char** argv)
{
	if (argc != 3) {
		fprintf(stderr, "usage: %s <workload> <threads>\n", argv[0]);
		return 2;
	}
	const char* workload = argv[1];
	int threads = atoi(argv[2]);
	if (threads < 1 || threads > MAX_THREADS) {
		fprintf(stderr, "threads must be between 1 and %d\n", MAX_THREADS);
		return 2;
	}
	Outcome outcome;
	if (strcmp(workload, "primes") == 0) {
		outcome = run_primes(threads);
	} else if (strcmp(workload, "tasks_pool") == 0) {
		outcome = run_fine_tasks_pool(threads);
	} else if (strcmp(workload, "tasks_pool_map") == 0) {
		outcome = run_fine_tasks_pool_map(threads);
	} else if (strcmp(workload, "messages_int") == 0) {
		outcome = run_messages_int(threads);
	} else if (strcmp(workload, "messages_int_batch") == 0) {
		outcome = run_messages_int_batch(threads);
	} else if (strcmp(workload, "messages_string") == 0) {
		outcome = run_messages_string(threads);
	} else if (strcmp(workload, "spawn") == 0) {
		outcome = run_spawn_latency(threads);
	} else if (strcmp(workload, "large") == 0) {
		outcome = run_large(threads);
	} else {
		fprintf(stderr, "unknown workload: %s\n", workload);
		return 2;
	}
	printf("result %lld time %.9f\n", (long long)outcome.value, outcome.seconds);
	return 0;
}
