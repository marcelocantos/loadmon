// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

using System.Buffers;
using System.ComponentModel;
using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Serialization;

if (!OperatingSystem.IsWindows())
{
    Console.Error.WriteLine("LoadmonWindows requires Windows.");
    return 1;
}

if (args.Length is < 1 or > 3 || !Guid.TryParse(args[0], out var guestId) ||
    (args.Length > 1 && (!int.TryParse(args[1], out var interval) || interval is < 1 or > 60)) ||
    (args.Length > 2 && (!int.TryParse(args[2], out var count) || count < 1)))
{
    Console.Error.WriteLine("Usage: LoadmonWindows <guest UUID> [interval seconds, 1–60] [sample count]");
    return 2;
}

var delay = TimeSpan.FromSeconds(args.Length > 1 ? int.Parse(args[1]) : 5);
var remaining = args.Length > 2 ? int.Parse(args[2]) : int.MaxValue;
using var cancellation = new CancellationTokenSource();
Console.CancelKeyPress += (_, e) => { e.Cancel = true; cancellation.Cancel(); };
using var timer = new PeriodicTimer(delay);
using var output = Console.OpenStandardOutput();
var buffer = new ArrayBufferWriter<byte>();
using var json = new Utf8JsonWriter(buffer);
var readings = new List<ProcessReading>();
var utcStart = DateTimeOffset.UtcNow;
var clock = Stopwatch.StartNew();
var frame = new GuestFrame(1, guestId, Guid.NewGuid(), Environment.ProcessorCount, readings);

try
{
    do
    {
        readings.Clear();
        frame.SampledAtUnixMs = (utcStart + clock.Elapsed).ToUnixTimeMilliseconds();
        foreach (var process in Process.GetProcesses())
        {
            using (process)
            {
                if (process.Id == 0)
                    continue;
                try
                {
                    readings.Add(new ProcessReading(process.Id, process.ProcessName,
                        process.StartTime.ToUniversalTime().Ticks, process.TotalProcessorTime.Ticks,
                        process.WorkingSet64));
                }
                catch (Win32Exception)
                {
                    // Protected processes are absent from the sample.
                }
                catch (InvalidOperationException)
                {
                    // A process can exit after enumeration.
                }
            }
        }

        buffer.Clear();
        json.Reset(buffer);
        JsonSerializer.Serialize(json, frame, WireJson.Default.GuestFrame);
        json.Flush();
        output.Write(buffer.WrittenSpan);
        output.WriteByte((byte)'\n');
        output.Flush();
    } while (--remaining > 0 && await timer.WaitForNextTickAsync(cancellation.Token));
}
catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
{
}
return 0;

internal sealed record ProcessReading(int Pid, string Name, long StartUtcTicks,
    long CpuTicks, long WorkingSetBytes);

internal sealed record GuestFrame(int Version, Guid GuestId, Guid SessionId, int LogicalProcessors,
    List<ProcessReading> Processes)
{
    public long SampledAtUnixMs { get; set; }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.SnakeCaseLower)]
[JsonSerializable(typeof(GuestFrame))]
internal sealed partial class WireJson : JsonSerializerContext;
