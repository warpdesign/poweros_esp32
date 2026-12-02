// SPDX-License-Identifier: MIT
// CThreads: threads on PowerOS - musl's pthreads and libc++'s std::thread,
// each a dos process: joins, a contended mutex, a condition variable
// between a producer and its consumers, a detached thread, thread-locals
// of each thread's own, std::async and an exit from a thread.
//
//   CThreads [exit]
#include <pthread.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <future>
#include <mutex>
#include <numeric>
#include <thread>
#include <vector>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CThreads 1.0 (02.12.2026)\r\n";

namespace {

thread_local int mine = 0;

struct Count {
    std::mutex lock;
    long value = 0;
};

void *pthread_body(void *arg)
{
    long n = (long)arg;
    mine = (int)n;
    usleep(1000 * (4 - n));
    return (void *)(n * n + mine);
}

std::atomic<int> detached_done{0};

void *detached_body(void *)
{
    detached_done = 1;
    return nullptr;
}

} // namespace

int main(int argc, char **argv)
{
    std::printf("cores: %u\n", std::thread::hardware_concurrency());

    // pthreads, joined with their results.
    pthread_t ids[4];
    for (long i = 0; i < 4; i++)
        pthread_create(&ids[i], nullptr, pthread_body, (void *)i);
    long sum = 0;
    for (auto id : ids) {
        void *r;
        pthread_join(id, &r);
        sum += (long)r;
    }
    std::printf("pthreads joined: %ld (want 20)\n", sum);

    // A detached one.
    pthread_t d;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&d, &attr, detached_body, nullptr);
    while (!detached_done)
        usleep(1000);
    std::printf("detached thread ran\n");

    // A contended mutex.
    Count count;
    std::vector<std::thread> workers;
    for (int t = 0; t < 8; t++)
        workers.emplace_back([&count] {
            for (int i = 0; i < 20000; i++) {
                std::lock_guard<std::mutex> held(count.lock);
                count.value++;
            }
        });
    for (auto &w : workers)
        w.join();
    std::printf("mutex count: %ld (want 160000)\n", count.value);

    // A producer and three consumers on a condition variable.
    std::mutex qlock;
    std::condition_variable ready;
    std::deque<int> queue;
    bool done = false;
    std::atomic<long> consumed{0};
    std::vector<std::thread> consumers;
    for (int c = 0; c < 3; c++)
        consumers.emplace_back([&] {
            for (;;) {
                std::unique_lock<std::mutex> held(qlock);
                ready.wait(held, [&] { return done || !queue.empty(); });
                if (queue.empty())
                    return;
                int v = queue.front();
                queue.pop_front();
                held.unlock();
                consumed += v;
            }
        });
    for (int i = 1; i <= 1000; i++) {
        {
            std::lock_guard<std::mutex> held(qlock);
            queue.push_back(i);
        }
        ready.notify_one();
    }
    {
        std::lock_guard<std::mutex> held(qlock);
        done = true;
    }
    ready.notify_all();
    for (auto &c : consumers)
        c.join();
    std::printf("consumed: %ld (want 500500)\n", consumed.load());

    // std::async, and a wait with a time limit.
    auto f = std::async(std::launch::async, [] {
        std::this_thread::sleep_for(std::chrono::milliseconds(60));
        return std::string("from async");
    });
    auto first = f.wait_for(std::chrono::milliseconds(5));
    std::printf("async: %s, then %s\n", first == std::future_status::timeout ? "not yet" : "ready?", f.get().c_str());

    std::printf("main's thread_local still %d\n", mine);

    if (argc > 1 && std::strcmp(argv[1], "exit") == 0) {
        std::thread([] {
            std::printf("exit(3) from a thread\n");
            std::fflush(stdout);
            std::exit(3);
        }).detach();
        for (;;)
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    // Threads still running as main returns are ended with the program.
    std::thread([] {
        for (;;)
            std::this_thread::sleep_for(std::chrono::seconds(1));
    }).detach();
    std::printf("bye\n");
    return 0;
}
