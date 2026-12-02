// SPDX-License-Identifier: MIT
// CXXHello: C++ on PowerOS - libc++ and libc++abi on musl, exceptions
// unwound by libunwind, static objects built and destroyed, iostreams,
// std::format, containers, a thread_local with a destructor, chrono,
// std::random_device and std::filesystem.
//
//   CXXHello [words...]
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <format>
#include <iostream>
#include <map>
#include <memory>
#include <random>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CXXHello 1.0 (02.12.2026)\r\n";

namespace {

struct Noisy {
    std::string name;
    explicit Noisy(std::string n) : name(std::move(n)) { std::printf("built %s\n", name.c_str()); }
    ~Noisy() { std::printf("destroyed %s\n", name.c_str()); }
};

Noisy global("a static object");

struct Error : std::runtime_error {
    int code;
    Error(const std::string &what, int c) : std::runtime_error(what), code(c) {}
};

int depth(int n)
{
    Noisy local(std::format("frame {}", n));
    if (n == 0)
        throw Error("thrown from the bottom", 42);
    return depth(n - 1) + 1;
}

thread_local Noisy per_thread("a thread_local");

} // namespace

int main(int argc, char **argv)
{
    std::cout << "Hello from C++ on PowerOS!" << std::endl;
    std::vector<std::string> args(argv, argv + argc);
    for (const auto &a : args)
        std::cout << std::format("arg: {:?}\n", a);

    try {
        depth(2);
    } catch (const Error &e) {
        std::cout << "caught: " << e.what() << ", code " << e.code << "\n";
    }
    try {
        std::vector<int> v(3);
        (void)v.at(10);
    } catch (const std::out_of_range &e) {
        std::cout << "caught std::out_of_range\n";
    }

    std::map<std::string, int> counts;
    std::istringstream words("the cat and the dog and the bird");
    for (std::string w; words >> w;)
        counts[w]++;
    for (const auto &[w, n] : counts)
        std::cout << w << '=' << n << ' ';
    std::cout << '\n';

    auto shared = std::make_shared<Noisy>("a shared object");
    std::cout << "use count " << shared.use_count() << ", " << per_thread.name << "\n";

    std::random_device rd;
    std::mt19937 gen(rd());
    std::uniform_int_distribution<int> dice(1, 6);
    std::cout << "dice: " << dice(gen) << ' ' << dice(gen) << ' ' << dice(gen) << "\n";

    auto t0 = std::chrono::steady_clock::now();
    std::vector<double> numbers(100000);
    std::generate(numbers.begin(), numbers.end(), [&] { return std::generate_canonical<double, 53>(gen); });
    std::sort(numbers.begin(), numbers.end());
    auto ms = std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - t0);
    std::cout << std::format("sorted 100000 doubles in {} us, median {:.3f}\n", ms.count(), numbers[50000]);

    namespace fs = std::filesystem;
    std::error_code ec;
    int n = 0;
    for (const auto &entry : fs::directory_iterator("/C", ec)) {
        if (n++ < 3)
            std::cout << "C: " << entry.path().filename().string() << (entry.is_directory() ? "/" : "") << "\n";
    }
    if (ec)
        std::cout << "directory_iterator: " << ec.message() << "\n";
    std::cout << "C: has " << n << " entries; cwd " << fs::current_path(ec).string() << "\n";
    return 0;
}
