// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <psapi.h>
#include <sddl.h>
#include <tlhelp32.h>

#include <charconv>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <string>
#include <string_view>
#include <thread>

namespace {
constexpr auto filetime_to_dotnet_ticks = 504911232000000000ULL;
constexpr DWORD frame_capacity = 1024 * 1024;
constexpr DWORD lock_timeout_ms = 1000;
constexpr wchar_t service_name[] = L"LoadmonWindowsNative";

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

struct SharedFrame {
    DWORD size;
    char bytes[frame_capacity];
};

class FrameView {
public:
    FrameView(HANDLE mapping, DWORD access)
        : data(static_cast<SharedFrame*>(MapViewOfFile(mapping, access, 0, 0, sizeof(SharedFrame)))) {}
    ~FrameView() { if (data) UnmapViewOfFile(data); }
    FrameView(const FrameView&) = delete;
    FrameView& operator=(const FrameView&) = delete;
    SharedFrame* const data;
};

std::wstring frame_name(const GUID& guest) {
    const auto id = uuid_string(guest);
    return L"Global\\Loadmon.Windows." + std::wstring(id.begin(), id.end());
}

bool write_stdout(std::string_view frame) {
    return std::fwrite(frame.data(), 1, frame.size(), stdout) == frame.size() && std::fflush(stdout) == 0;
}

int read_latest(const GUID& guest) {
    const auto name = frame_name(guest);
    Handle mapping(OpenFileMappingW(FILE_MAP_READ, FALSE, name.c_str()));
    Handle lock(OpenMutexW(SYNCHRONIZE | MUTEX_MODIFY_STATE, FALSE, (name + L".lock").c_str()));
    if (!mapping || !lock) return 3;
    FrameView view(mapping.get(), FILE_MAP_READ);
    if (!view.data) return 3;
    const auto state = WaitForSingleObject(lock.get(), lock_timeout_ms);
    if (state == WAIT_ABANDONED) { ReleaseMutex(lock.get()); return 3; }
    if (state != WAIT_OBJECT_0) return 3;
    std::string frame;
    if (view.data->size > 0 && view.data->size <= frame_capacity) {
        frame.assign(view.data->bytes, view.data->size);
    }
    ReleaseMutex(lock.get());
    if (frame.empty()) return 3;
    return write_stdout(frame) ? 0 : 1;
}

int collect(const GUID& guest, int interval, int count, HANDLE stop = nullptr,
            SharedFrame* shared = nullptr, HANDLE lock = nullptr) {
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
        if (sample(frame)) {
            frame += "]}\n";
            if (shared) {
                const auto state = WaitForSingleObject(lock, lock_timeout_ms);
                if (state != WAIT_OBJECT_0 && state != WAIT_ABANDONED) return 1;
                shared->size = 0;
                if (frame.size() <= frame_capacity) {
                    std::memcpy(shared->bytes, frame.data(), frame.size());
                    shared->size = static_cast<DWORD>(frame.size());
                }
                ReleaseMutex(lock);
            } else if (!write_stdout(frame)) {
                return 1;
            }
        } else if (!shared) {
            std::cerr << "Could not read the Windows process snapshot\n";
            return 1;
        }
        if (count && --count == 0) break;
        next += seconds(interval);
        if (next < now) next = now + seconds(interval);
        if (stop) {
            const auto delay = ceil<milliseconds>(next - steady_clock::now()).count();
            const auto state = WaitForSingleObject(stop, static_cast<DWORD>(delay > 0 ? delay : 0));
            if (state == WAIT_OBJECT_0) break;
            if (state != WAIT_TIMEOUT) return 1;
        } else {
            std::this_thread::sleep_until(next);
        }
    } while (true);
    return 0;
}

GUID service_guest{};
int service_interval = 5;

DWORD WINAPI service_control(DWORD control, DWORD, void*, void* stop) {
    if (control == SERVICE_CONTROL_STOP || control == SERVICE_CONTROL_SHUTDOWN) {
        SetEvent(stop);
        return NO_ERROR;
    }
    return ERROR_CALL_NOT_IMPLEMENTED;
}

void WINAPI service_main(DWORD, wchar_t**) {
    Handle stop(CreateEventW(nullptr, TRUE, FALSE, nullptr));
    if (!stop) return;
    auto status_handle = RegisterServiceCtrlHandlerExW(service_name, service_control, stop.get());
    if (!status_handle) return;
    SERVICE_STATUS status{SERVICE_WIN32_OWN_PROCESS, SERVICE_START_PENDING, 0, NO_ERROR, 0, 1, 3000};
    SetServiceStatus(status_handle, &status);

    // SQL Server and other process counters stay local to SYSTEM and elevated readers.
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    int result = 1;
    if (ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"D:P(A;;GA;;;SY)(A;;GA;;;BA)", SDDL_REVISION_1, &descriptor, nullptr)) {
        SECURITY_ATTRIBUTES security{sizeof(SECURITY_ATTRIBUTES), descriptor, FALSE};
        const auto name = frame_name(service_guest);
        Handle mapping(CreateFileMappingW(INVALID_HANDLE_VALUE, &security, PAGE_READWRITE, 0,
                                          sizeof(SharedFrame), name.c_str()));
        const bool created = mapping && GetLastError() != ERROR_ALREADY_EXISTS;
        Handle lock(CreateMutexW(&security, FALSE, (name + L".lock").c_str()));
        LocalFree(descriptor);
        if (created && lock) {
            FrameView view(mapping.get(), FILE_MAP_WRITE);
            if (view.data) {
                status = {SERVICE_WIN32_OWN_PROCESS, SERVICE_RUNNING,
                          SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN, NO_ERROR, 0, 0, 0};
                SetServiceStatus(status_handle, &status);
                result = collect(service_guest, service_interval, 0, stop.get(), view.data, lock.get());
            }
        }
    }
    status = {SERVICE_WIN32_OWN_PROCESS, SERVICE_STOPPED, 0,
              static_cast<DWORD>(result ? ERROR_SERVICE_SPECIFIC_ERROR : NO_ERROR),
              static_cast<DWORD>(result), 0, 0};
    SetServiceStatus(status_handle, &status);
}
}

int main(int argc, char** argv) {
    int interval = 5;
    int count = 0;
    GUID guest{};
    const std::string_view mode = argc > 1 ? argv[1] : "";
    const bool service = mode == "--service";
    const bool latest = mode == "--latest";
    const int id_index = service || latest ? 2 : 1;
    const std::string_view id = argc > id_index ? argv[id_index] : "";
    if (argc > (latest ? 3 : 4) || id.size() != 36 ||
        FAILED(CLSIDFromString((L"{" + std::wstring(id.begin(), id.end()) + L"}").c_str(), &guest)) ||
        (argc > id_index + 1 && (!parse_positive(argv[id_index + 1], interval) || interval > 60)) ||
        (!service && !latest && argc > 3 && !parse_positive(argv[3], count))) {
        std::cerr << "Usage: LoadmonWindowsNative <guest UUID> [seconds, 1-60] [sample count]\n"
                  << "       LoadmonWindowsNative --service <guest UUID> [seconds, 1-60]\n"
                  << "       LoadmonWindowsNative --latest <guest UUID>\n";
        return 2;
    }
    if (latest) return read_latest(guest);
    if (service) {
        service_guest = guest;
        service_interval = interval;
        wchar_t name[] = L"LoadmonWindowsNative";
        SERVICE_TABLE_ENTRYW table[] = {{name, service_main}, {nullptr, nullptr}};
        if (StartServiceCtrlDispatcherW(table)) return 0;
        std::cerr << "Could not connect to Service Control Manager (" << GetLastError() << ")\n";
        return 1;
    }
    return collect(guest, interval, count);
}
