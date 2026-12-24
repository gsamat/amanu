using System.Runtime.InteropServices;
using Amanu.App;
using NAudio.Wave;
using Xunit;

namespace Amanu.Audio.Tests;

public sealed class TrackWriterAlignmentTests : IDisposable
{
    private readonly string directory = Path.Combine(Path.GetTempPath(), "amanu-align-" + Guid.NewGuid().ToString("N"));

    public TrackWriterAlignmentTests() => Directory.CreateDirectory(directory);

    public void Dispose() => Directory.Delete(directory, recursive: true);

    [Fact]
    public void Sub_50ms_initial_offset_is_aligned_to_qpc_origin()
    {
        var path = Path.Combine(directory, "startup.wav");
        var format = WaveFormat.CreateIeeeFloatWaveFormat(48_000, 1);
        const long origin = 10_000_000;
        var packet = FloatPacket(480, 0.5f); // 10 ms

        // First packet arrives 35 ms after recording origin (below the old 50 ms deadband).
        using (var writer = new TrackWriter(path, format, origin))
        {
            writer.Write(packet, false, origin + 350_000, false);
            writer.Write(packet, false, origin + 450_000, false);
        }

        using var reader = new WaveFileReader(path);
        var expectedFrames = 1_680 + 960; // 35 ms leading silence + 20 ms audio
        Assert.Equal(expectedFrames * format.BlockAlign, reader.Length);
    }

    [Fact]
    public void Pre_origin_first_packet_is_trimmed_to_start_at_qpc_origin()
    {
        var path = Path.Combine(directory, "pre-origin.wav");
        var format = WaveFormat.CreateIeeeFloatWaveFormat(48_000, 1);
        const long origin = 10_000_000;
        var packet = FloatPacket(480, 0.25f); // 10 ms

        using (var writer = new TrackWriter(path, format, origin))
        {
            // Packet started 4 ms before origin -> trim 4 ms, keep 6 ms (288 frames).
            writer.Write(packet, false, origin - 40_000, false);
        }

        using var reader = new WaveFileReader(path);
        Assert.Equal(288 * format.BlockAlign, reader.Length);
    }

    [Fact]
    public void Clock_drift_in_either_direction_stays_within_a_few_milliseconds_of_qpc()
    {
        var format = WaveFormat.CreateIeeeFloatWaveFormat(48_000, 1);
        const long origin = 10_000_000;
        const int packetFrames = 480; // nominal 10 ms
        var packet = FloatPacket(packetFrames, 0.25f);

        // Simulate a fast clock (+500 ppm -> 50 ms ahead over 100 s if uncorrected)
        // and a slow clock (-500 ppm -> 50 ms behind over 100 s if uncorrected).
        foreach (var step100ns in new[] { 99_950L, 100_050L })
        {
            var path = Path.Combine(directory, $"drift-{step100ns}.wav");
            const int totalPackets = 10_000; // ~100 seconds
            using (var writer = new TrackWriter(path, format, origin))
            {
                for (var i = 0; i < totalPackets; i++)
                    writer.Write(packet, false, origin + i * step100ns, false);
            }

            using var reader = new WaveFileReader(path);
            var actualFrames = reader.Length / format.BlockAlign;
            var expectedEndFrames = (long)Math.Round(totalPackets * step100ns * (double)format.SampleRate / 10_000_000.0);
            var driftMs = Math.Abs(actualFrames - expectedEndFrames) * 1000.0 / format.SampleRate;
            Assert.True(driftMs <= 3.0, $"step={step100ns} drifted by {driftMs:F2} ms (actual={actualFrames}, expected={expectedEndFrames})");
        }
    }

    [Fact]
    public void Large_negative_timestamp_jump_drops_excess_frames_instead_of_running_ahead()
    {
        var path = Path.Combine(directory, "jump-ahead.wav");
        var format = WaveFormat.CreateIeeeFloatWaveFormat(48_000, 1);
        const long origin = 10_000_000;
        var packet = FloatPacket(480, 0.5f); // 10 ms

        using (var writer = new TrackWriter(path, format, origin))
        {
            for (var i = 0; i < 10; i++)
                writer.Write(packet, false, origin + i * 100_000L, false);
            // Burst of packets 30 ms behind current frame position (track ahead by 30 ms).
            writer.Write(packet, false, origin + 700_000L, false);
            writer.Write(packet, false, origin + 800_000L, false);
            writer.Write(packet, false, origin + 900_000L, false);
            writer.Write(packet, false, origin + 1_000_000L, false);
        }

        using var reader = new WaveFileReader(path);
        var actualFrames = reader.Length / format.BlockAlign;
        // Timeline ends at 110 ms (5280 frames), not 140 ms (6720 frames).
        Assert.Equal(5_280, actualFrames);
    }

    [Fact]
    public void Timestamp_error_packets_do_not_corrupt_alignment()
    {
        var path = Path.Combine(directory, "timestamp-error.wav");
        var format = WaveFormat.CreateIeeeFloatWaveFormat(48_000, 1);
        const long origin = 10_000_000;
        var packet = FloatPacket(480, 0.25f); // 10 ms

        using (var writer = new TrackWriter(path, format, origin))
        {
            writer.Write(packet, false, origin, false);
            // Flagged timestamp error with bogus 10-second jump must not pad silence.
            writer.Write(packet, false, origin + 100_000_000L, true);
            writer.Write(packet, false, origin + 200_000L, false);
        }

        using var reader = new WaveFileReader(path);
        Assert.Equal(3 * 480 * format.BlockAlign, reader.Length);
    }

    private static byte[] FloatPacket(int frames, float value)
    {
        var bytes = new byte[frames * sizeof(float)];
        MemoryMarshal.Cast<byte, float>(bytes.AsSpan()).Fill(value);
        return bytes;
    }
}
