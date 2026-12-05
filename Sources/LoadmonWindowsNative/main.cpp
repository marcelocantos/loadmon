// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <psapi.h>
#include <tlhelp32.h>

#include <charconv>
#include <chrono>
#include <cstdio>
#include <iostream>
#include <string>
#include <string_view>
#include <thread>

namespace {
constexpr auto filetime_to_dotnet_ticks = 504911232000000000ULL;

class Handle {
public:
    explicit Handle(HANDLE value) : value_(value) {}
    ~Handle() { if (*this) CloseHandle(value_); }
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    explicit operator bool() const { return value_ && value_ != INVALID_HANDLE_VALUE; }
    HANDLE get() const { return value_; }

private:
    HANDLE value_;
};

unsigned long long ticks(FILETIME value) {
    return (static_cast<unsigned long long>(value.dwHighDateTime) << 32) | value.dwLowDateTime;
}

void append_name(std::string& frame, std::wstring_view name) {
    if (name.ends_with(L".exe") || name.ends_with(L".EXE")) name.remove_suffix(4);
    char utf8[MAX_PATH * 3];
    const int length = WideCharToMultiByte(CP_UTF8, 0, name.data(), static_cast<int>(name.size()),
                                           utf8, sizeof utf8, nullptr, nullptr);
    frame += '"';
    for (const unsigned char byte : std::string_view(utf8, length)) {
        if (byte == '"' || byte == '\\') frame += '\\';
        if (byte < 32) {
            char escape[7];
            std::snprintf(escape, sizeof escape, "\\u%04x", static_cast<unsigned>(byte));
            frame += escape;
        } else {
            frame += static_cast<char>(byte);
        }
    }
    frame += '"';
}

bool sample(std::string& frame) {
    Handle snapshot(CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0));
    PROCESSENTRY32W entry{};
    entry.dwSize = sizeof entry;
    if (!snapshot || !Process32FirstW(snapshot.get(), &entry)) return false;

    bool first = true;
    do {
        if (!entry.th32ProcessID) continue;
        Handle process(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, entry.th32ProcessID));
        FILETIME started{}, exited{}, kernel{}, user{};
        PROCESS_MEMORY_COUNTERS memory{};
        if (!process || !GetProcessTimes(process.get(), &started, &exited, &kernel, &user) ||
            ticks(exited) != 0 || !K32GetProcessMemoryInfo(process.get(), &memory, sizeof memory)) continue;

        if (!first) frame += ',';
        first = false;
        frame += "{\"pid\":" + std::to_string(entry.th32ProcessID) + ",\"name\":";
        append_name(frame, entry.szExeFile);
        frame += ",\"start_utc_ticks\":" + std::to_string(ticks(started) + filetime_to_dotnet_ticks);
        frame += ",\"cpu_ticks\":" + std::to_string(ticks(kernel) + ticks(user));
        frame += ",\"working_set_bytes\":" + std::to_string(memory.WorkingSetSize) + '}';
    } while (Process32NextW(snapshot.get(), &entry));
    return GetLastError() == ERROR_NO_MORE_FILES;
}

std::string uuid_string(const GUID& id) {
    wchar_t wide[39];
    StringFromGUID2(id, wide, 39);
    std::string uuid;
    for (const auto ch : std::wstring_view(wide + 1, 36)) {
        uuid += static_cast<char>(ch >= L'A' && ch <= L'F' ? ch + (L'a' - L'A') : ch);
    }
    return uuid;
}

bool parse_positive(std::string_view text, int& value) {
    const auto [end, error] = std::from_chars(text.data(), text.data() + text.size(), value);
    return error == std::errc{} && end == text.data() + text.size() && value > 0;
}
}

int main(int argc, char** argv) {
    int interval = 5;
    int count = 0;
    GUID guest{};
    const std::string_view id = argc > 1 ? argv[1] : "";
    if (argc > 4 || id.size() != 36 ||
        FAILED(CLSIDFromString((L"{" + std::wstring(id.begin(), id.end()) + L"}").c_str(), &guest)) ||
        (argc > 2 && (!parse_positive(argv[2], interval) || interval > 60)) ||
        (argc > 3 && !parse_positive(argv[3], count))) {
        std::cerr << "Usage: LoadmonWindowsNative <guest UUID> [interval seconds, 1-60] [sample count]\n";
        return 2;
    }

    GUID session{};
    if (FAILED(CoCreateGuid(&session))) return 1;
    const std::string prefix = "{\"version\":1,\"guest_id\":\"" + uuid_string(guest) +
        "\",\"session_id\":\"" + uuid_string(session) + "\",\"logical_processors\":" +
        std::to_string(GetActiveProcessorCount(ALL_PROCESSOR_GROUPS)) + ",\"sampled_at_unix_ms\":";
    using namespace std::chrono;
    const auto utc_start = system_clock::now();
    const auto start = steady_clock::now();
    auto next = start;
    std::string frame;
    frame.reserve(32 * 1024);
    do {
        const auto now = steady_clock::now();
        frame = prefix;
        frame += std::to_string(duration_cast<milliseconds>((utc_start + (now - start)).time_since_epoch()).count());
        frame += ",\"processes\":[";
        if (!sample(frame)) {
            std::cerr << "Could not read the Windows process snapshot\n";
            return 1;
        }
        frame += "]}\n";
        if (std::fwrite(frame.data(), 1, frame.size(), stdout) != frame.size() || std::fflush(stdout)) return 1;
        if (count && --count == 0) break;
        next += seconds(interval);
        if (next < now) next = now + seconds(interval);
        std::this_thread::sleep_until(next);
    } while (true);
}
