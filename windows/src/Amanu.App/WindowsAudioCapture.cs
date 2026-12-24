using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading.Channels;
using Amanu.Core.Recording;
using Amanu.Core.Sessions;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace Amanu.App;

public delegate void LiveAudioHandler(bool microphone, ReadOnlySpan<byte> data, WaveFormat format, bool silent, long offsetMs);
public interface ILiveAudioSource
{
    bool IsRunning { get; }
    long ElapsedMs { get; }
    event LiveAudioHandler? LiveAudioAvailable;
    event EventHandler? CaptureStarted;
    Func<Task>? LiveStopping { get; set; }
}

/// <summary>Two durable tracks. Device replacement never reopens or truncates a track file.</summary>
public sealed class WindowsAudioCapture : IAudioCapture, ILiveAudioSource
{
    private sealed class Track(bool microphone)
    {
        public bool Microphone { get; } = microphone;
        public string? Endpoint;
        public IAudioEndpointRecorder? Recorder;
        public TrackWriter? Writer;
        public string? Error;
        public readonly AudioPeakMeter Meter = new();
    }
    private readonly Track mic = new(true), system = new(false);
    private readonly Func<AudioDeviceSelection> selection;
    private readonly IAudioEndpointFactory factory;
    private readonly SemaphoreSlim gate = new(1, 1);
    private long startedAt100ns;
    private volatile bool paused;
    private volatile bool running;
    private string? processFamily;
    private string? sourceProcessFamily;
    private CancellationTokenSource? deviceWatch;
    private Task? watching;
    private Channel<string>? deviceEvents;
    private Task? writingEvents;

    public WindowsAudioCapture(Func<AudioDeviceSelection>? selection = null) : this(selection ?? (() => new("", "")), new WindowsAudioEndpointFactory()) { }
    internal WindowsAudioCapture(Func<AudioDeviceSelection> selection, IAudioEndpointFactory factory) { this.selection = selection; this.factory = factory; }
    public bool IsRunning => running;
    public long ElapsedMs => (TrackWriter.Now100ns() - startedAt100ns) / 10_000;
    public double MicrophoneLevel => paused ? 0 : mic.Meter.Level;
    public double SystemLevel => paused ? 0 : system.Meter.Level;
    public string? MicrophoneError => Volatile.Read(ref mic.Error);
    public string? SystemError => Volatile.Read(ref system.Error);
    public event LiveAudioHandler? LiveAudioAvailable;
    public event EventHandler? CaptureStarted;
    public event EventHandler<string>? TrackLost;
    public Func<Task>? LiveStopping { get; set; }

    public Task StartAsync(SessionHandle session, string? processFamily, CancellationToken cancellationToken) => Task.Run(async () =>
    {
        await gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (running || mic.Recorder is not null || system.Recorder is not null) throw new InvalidOperationException("Capture is already running.");
            cancellationToken.ThrowIfCancellationRequested();
            startedAt100ns = TrackWriter.Now100ns(); this.processFamily = processFamily; sourceProcessFamily = session.ProcessFamily; paused = false;
            var choices = selection();
            try
            {
                await OpenAndStartMicrophoneAsync(session, choices.Microphone, cancellationToken).ConfigureAwait(false);
                await OpenAsync(system, factory.Resolve(false, choices.Output)).ConfigureAwait(false);
                system.Writer = new TrackWriter(session.SystemTrack, system.Recorder!.WaveFormat, startedAt100ns);
                system.Recorder.StartRecording();
                running = true;
                deviceEvents = Channel.CreateUnbounded<string>(new() { SingleReader = true });
                var journal = deviceEvents;
                writingEvents = Task.Run(async () =>
                {
                    try
                    {
                        await foreach (var entry in journal.Reader.ReadAllAsync().ConfigureAwait(false))
                            await File.AppendAllTextAsync(Path.Combine(session.Directory, "audio-events.jsonl"), entry + Environment.NewLine).ConfigureAwait(false);
                    }
                    catch (IOException) { /* Audio capture does not depend on the diagnostic file. */ }
                    catch (UnauthorizedAccessException) { }
                });
                deviceWatch = new CancellationTokenSource();
                watching = WatchDevicesAsync(deviceWatch.Token);
                CaptureStarted?.Invoke(this, EventArgs.Empty);
            }
            catch { await ReleaseTracksAsync().ConfigureAwait(false); throw; }
        }
        finally { gate.Release(); }
    }, cancellationToken);

    private const int AudclntENotInitialized = unchecked((int)0x88890001);

    private async Task OpenAndStartMicrophoneAsync(SessionHandle session, string microphoneSelection, CancellationToken cancellationToken)
    {
        try
        {
            await OpenAsync(mic, factory.Resolve(true, microphoneSelection)).ConfigureAwait(false);
            mic.Writer = new TrackWriter(session.MicrophoneTrack, mic.Recorder!.WaveFormat, startedAt100ns);
            mic.Recorder.StartRecording();
        }
        catch (COMException exception) when (exception.HResult == AudclntENotInitialized)
        {
            // Some WASAPI endpoints fail initial activation or startup with
            // AUDCLNT_E_NOT_INITIALIZED. Dispose the broken client and reopen once;
            // never reuse the failed client or retry permission errors.
            await ReleaseRecorderAsync(mic).ConfigureAwait(false);
            mic.Writer?.Dispose();
            mic.Writer = null;
            cancellationToken.ThrowIfCancellationRequested();
            await OpenAsync(mic, factory.Resolve(true, microphoneSelection)).ConfigureAwait(false);
            mic.Writer = new TrackWriter(session.MicrophoneTrack, mic.Recorder!.WaveFormat, startedAt100ns);
            mic.Recorder.StartRecording();
        }
    }

    private async Task OpenAsync(Track track, string endpoint)
    {
        var recorder = await factory.CreateAsync(track.Microphone, endpoint, track.Microphone ? null : processFamily).ConfigureAwait(false);
        track.Recorder = recorder; track.Endpoint = endpoint; track.Error = null; track.Meter.Clear();
        recorder.DataAvailable += (ReadOnlySpan<byte> data, AudioClientBufferFlags flags, long position, long at) =>
        {
            if (!ReferenceEquals(track.Recorder, recorder)) return;
            var silent = paused || flags.HasFlag(AudioClientBufferFlags.Silent);
            var invalidTime = flags.HasFlag(AudioClientBufferFlags.TimestampError);
            track.Meter.Observe(data, silent);
            track.Writer?.Write(data, silent, at, invalidTime);
            LiveAudioAvailable?.Invoke(track.Microphone, data, recorder.WaveFormat, silent,
                ((at > 0 && !invalidTime ? at : TrackWriter.Now100ns()) - startedAt100ns) / 10_000);
        };
        recorder.RecordingStopped += (_, args) =>
        {
            if (!ReferenceEquals(track.Recorder, recorder) || args.Exception is null) return;
            ReportLost(track, args.Exception);
        };
    }

    private void ReportLost(Track track, Exception exception)
    {
        var first = track.Error is null; track.Error = exception.Message; track.Meter.Clear();
        if (first) { RecordDeviceEvent(track, "unavailable"); TrackLost?.Invoke(this, track.Microphone ? "mic" : "system"); }
    }

    private void RecordDeviceEvent(Track track, string kind) => deviceEvents?.Writer.TryWrite(JsonSerializer.Serialize(new
    {
        at_ms = Math.Max(0, ElapsedMs), track = track.Microphone ? "mic" : "system", state = kind,
    }));

    public Task RefreshDevicesAsync() => Task.Run(async () =>
    {
        await gate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (!running) return;
            var choices = selection();
            foreach (var track in new[] { mic, system })
            {
                try
                {
                    var endpoint = factory.Resolve(track.Microphone, track.Microphone ? choices.Microphone : choices.Output);
                    if (endpoint == track.Endpoint && track.Error is null && track.Recorder is not null) continue;
                    var wasLost = track.Error is not null;
                    RecordDeviceEvent(track, "switching");
                    await ReleaseRecorderAsync(track).ConfigureAwait(false);
                    await OpenAsync(track, endpoint).ConfigureAwait(false);
                    // Every endpoint is opened at the same float format: a device
                    // change can keep writing to the existing WAV and live stream.
                    track.Recorder!.StartRecording();
                    RecordDeviceEvent(track, wasLost ? "resumed" : "changed");
                }
                catch (Exception exception)
                {
                    try { await ReleaseRecorderAsync(track).ConfigureAwait(false); }
                    catch (Exception) { /* Preserve the reason capture failed. */ }
                    ReportLost(track, exception);
                }
            }
        }
        finally { gate.Release(); }
    });

    public async Task SetSystemAudioScopeAsync(bool wholeSystem)
    {
        await gate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (!running) return;
            var next = wholeSystem ? null : sourceProcessFamily;
            if (next != processFamily) { processFamily = next; system.Endpoint = null; }
        }
        finally { gate.Release(); }
        await RefreshDevicesAsync().ConfigureAwait(false);
    }

    private async Task WatchDevicesAsync(CancellationToken token)
    {
        try
        {
            using var timer = new PeriodicTimer(TimeSpan.FromSeconds(2));
            while (await timer.WaitForNextTickAsync(token).ConfigureAwait(false)) await RefreshDevicesAsync().ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception) { /* The explicit refresh reports per-track errors. */ }
    }

    public Task<CaptureStopResult> StopAsync(CancellationToken cancellationToken) => Task.Run(async () =>
    {
        await gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        var watch = deviceWatch; var watchTask = watching;
        try
        {
            watch?.Cancel(); deviceWatch = null; watching = null;
            running = false;
            try { if (LiveStopping is { } stopLive) await stopLive().ConfigureAwait(false); }
            finally { await ReleaseTracksAsync().ConfigureAwait(false); }
            return new CaptureStopResult(0, 0);
        }
        finally
        {
            gate.Release();
            try { if (watchTask is not null) await watchTask.ConfigureAwait(false); }
            finally { watch?.Dispose(); }
        }
    }, cancellationToken);

    public Task SetPausedAsync(bool value, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested(); paused = value; mic.Meter.Clear(); system.Meter.Clear(); return Task.CompletedTask;
    }
    private static async Task ReleaseRecorderAsync(Track track)
    {
        var recorder = track.Recorder; track.Recorder = null; track.Meter.Clear();
        if (recorder is null) return;
        try { recorder.StopRecording(); }
        finally { await recorder.DisposeAsync().ConfigureAwait(false); }
    }
    private async Task ReleaseTracksAsync()
    {
        running = false;
        foreach (var track in new[] { mic, system })
        {
            try { await ReleaseRecorderAsync(track).ConfigureAwait(false); }
            catch (Exception exception) { ReportLost(track, exception); }
            try { track.Writer?.Dispose(); }
            catch (Exception exception) { ReportLost(track, exception); }
            finally { track.Writer = null; track.Endpoint = null; track.Meter.Clear(); }
        }
        deviceEvents?.Writer.TryComplete();
        if (writingEvents is not null) await writingEvents.ConfigureAwait(false);
        deviceEvents = null; writingEvents = null;
    }
    public async ValueTask DisposeAsync() => await StopAsync(default).ConfigureAwait(false);
}

/// <summary>
/// One track's WAV file, kept on the recording's timeline. Loopback capture sends
/// nothing at all while nothing plays, and a device change leaves a hole; either
/// way the missing time is written as silence, measured from the packet's own QPC
/// timestamp — from the moment the recording started, so both files begin at the
/// same instant and stay aligned even when a crash loses everything held in
/// memory. A single gap is padded up to a cap, so a clock that jumps cannot write
/// gigabytes of zeros.
/// </summary>
/// <remarks>
/// The WASAPI callback only copies the packet into a queue. Writing — the gaps
/// above all, which can be minutes of zeros — happens on a thread of its own, so
/// the capture thread never stalls and the audio after a gap is not lost to a
/// buffer overrun. Whatever a write throws, the queue keeps draining and the
/// file is closed at the end: a writer fault must neither hold the recording in
/// memory nor leave the track locked for the transcription that follows.
/// </remarks>
internal sealed class TrackWriter : IDisposable
{
    private static readonly long MaximumGap100ns = TimeSpan.FromMinutes(30).Ticks;
    private readonly Lock gate = new();
    private readonly ITrackFile writer;
    private readonly WaveFormat format;
    private readonly long origin100ns;
    private readonly long largeJumpFrames;
    private readonly long smallDriftFrames;
    private readonly long silentSnapFrames;
    private readonly byte[] zeros;
    private readonly System.Threading.Channels.Channel<Packet> packets =
        System.Threading.Channels.Channel.CreateUnbounded<Packet>(new() { SingleReader = true, SingleWriter = true });
    private readonly Task drain;
    private bool hasAlignedStart;
    private bool trimmingExcess;
    private long framesWritten;
    private double smoothedDriftFrames;
    private long lastFlush100ns;

    private readonly record struct Packet(byte[] Data, int Length, bool Silent, long At100ns, bool TimestampValid);

    public TrackWriter(string path, WaveFormat format, long origin100ns)
        : this(new Rf64WaveWriter(path, format), format, origin100ns) { }

    internal TrackWriter(ITrackFile file, WaveFormat format, long origin100ns)
    {
        this.format = format;
        this.origin100ns = origin100ns;
        // 20 ms distinguishes genuine gaps or jumps (loopback pauses, device
        // switches, post-stall bursts) from ordinary hardware clock drift.
        largeJumpFrames = Math.Max(1, format.SampleRate / 50);
        // 2 ms sustained drift triggers gentle click-free resampling (<= 1%)
        // so two independent device clocks stay within a few ms of QPC and
        // never flip causal echo order downstream.
        smallDriftFrames = Math.Max(1, format.SampleRate / 500);
        // On digital silence we can snap 1 ms+ drift cleanly with no artifact.
        silentSnapFrames = Math.Max(1, format.SampleRate / 1000);
        writer = file;
        zeros = new byte[Math.Max(format.BlockAlign, format.AverageBytesPerSecond / 10 / format.BlockAlign * format.BlockAlign)];
        drain = Task.Run(DrainAsync);
    }

    /// <summary>Always zero: every track starts at the recording's start, padded with silence until its first sound.</summary>
    public int OffsetMs => 0;

    public static long Now100ns() => (long)(Stopwatch.GetTimestamp() * (10_000_000.0 / Stopwatch.Frequency));

    /// <summary>Called on the capture thread: copies and queues, nothing more.</summary>
    public void Write(ReadOnlySpan<byte> buffer, bool silent, long qpc100ns, bool timestampError)
    {
        var copy = System.Buffers.ArrayPool<byte>.Shared.Rent(Math.Max(1, buffer.Length));
        buffer.CopyTo(copy);
        var valid = qpc100ns > 0 && !timestampError;
        long at;
        if (valid)
        {
            at = qpc100ns;
        }
        else
        {
            // When falling back to wall-clock time on the capture callback,
            // shift back by the packet duration so `at` marks the packet start
            // like WASAPI's pu64QPCPosition.
            var packetFrames = buffer.Length / format.BlockAlign;
            var duration100ns = packetFrames * 10_000_000L / format.SampleRate;
            at = Now100ns() - duration100ns;
        }
        if (!packets.Writer.TryWrite(new Packet(copy, buffer.Length, silent, at, valid)))
            System.Buffers.ArrayPool<byte>.Shared.Return(copy);
    }

    private async Task DrainAsync()
    {
        await foreach (var packet in packets.Reader.ReadAllAsync().ConfigureAwait(false))
        {
            try
            {
                lock (gate) WritePacket(packet);
            }
            catch (Exception)
            {
                // A full disk, a closed file or any other writer fault: that audio is
                // lost, and the recording carries on with what was written. The loop
                // must not end here, or every later packet would pile up in memory.
            }
            finally
            {
                System.Buffers.ArrayPool<byte>.Shared.Return(packet.Data);
            }
        }
    }

    private void WritePacket(Packet packet)
    {
        var blockAlign = format.BlockAlign;
        var packetFrames = packet.Length / blockAlign;
        if (packetFrames <= 0) return;

        var maxGapFrames = MaximumGap100ns * format.SampleRate / 10_000_000;
        var expected = (long)Math.Round((packet.At100ns - origin100ns) * (double)format.SampleRate / 10_000_000.0);

        // First packet: align to the exact QPC origin with zero deadband.
        // Skipping sub-50 ms initial offsets used to leave mic and system
        // permanently misaligned by tens of milliseconds from frame 0.
        if (!hasAlignedStart)
        {
            hasAlignedStart = true;
            smoothedDriftFrames = 0;
            if (expected > 0)
            {
                var gap = Math.Min(expected, maxGapFrames);
                WriteSilence(gap * blockAlign);
                framesWritten += gap;
                WriteRaw(packet, 0, packetFrames);
            }
            else if (expected < 0)
            {
                var trim = Math.Min(-expected, packetFrames);
                var keep = packetFrames - trim;
                if (keep > 0) WriteRaw(packet, (int)trim, (int)keep);
            }
            else
            {
                WriteRaw(packet, 0, packetFrames);
            }
            MaybeFlush(packet.At100ns);
            return;
        }

        // Ignore unreliable WASAPI timestamps for drift adjustment rather than
        // letting a flagged glitch corrupt track timing.
        if (!packet.TimestampValid)
        {
            WriteRaw(packet, 0, packetFrames);
            MaybeFlush(packet.At100ns);
            return;
        }

        var drift = expected - framesWritten;

        if (drift >= largeJumpFrames)
        {
            trimmingExcess = false;
            var gap = Math.Min(drift, maxGapFrames);
            WriteSilence(gap * blockAlign);
            framesWritten += gap;
            smoothedDriftFrames = 0;
            WriteRaw(packet, 0, packetFrames);
        }
        else if (drift <= -largeJumpFrames || (trimmingExcess && drift < 0))
        {
            trimmingExcess = true;
            var drop = Math.Min(-drift, packetFrames);
            var keep = packetFrames - drop;
            smoothedDriftFrames = 0;
            if (drop < packetFrames) trimmingExcess = false;
            if (keep > 0) WriteRaw(packet, (int)drop, (int)keep);
        }
        else if (packet.Silent)
        {
            trimmingExcess = false;
            if (drift >= silentSnapFrames)
            {
                WriteSilence((drift + packetFrames) * blockAlign);
                framesWritten += drift + packetFrames;
                smoothedDriftFrames = 0;
            }
            else if (drift <= -silentSnapFrames)
            {
                var keep = Math.Max(0, packetFrames + drift);
                if (keep > 0)
                {
                    WriteSilence(keep * blockAlign);
                    framesWritten += keep;
                }
                smoothedDriftFrames = 0;
            }
            else
            {
                WriteSilence(packetFrames * blockAlign);
                framesWritten += packetFrames;
            }
        }
        else
        {
            trimmingExcess = false;
            // Smooth out single-packet WASAPI timestamp jitter; only correct
            // sustained hardware clock drift, and slew at <= 1% per packet via
            // linear resampling so speech stays click-free.
            smoothedDriftFrames = smoothedDriftFrames * 0.8 + drift * 0.2;
            if (Math.Abs(smoothedDriftFrames) >= smallDriftFrames
                && Math.Sign(drift) == Math.Sign(smoothedDriftFrames))
            {
                var maxStep = Math.Max(1, packetFrames / 100);
                var delta = Math.Clamp((int)Math.Round(smoothedDriftFrames), -maxStep, maxStep);
                var targetFrames = Math.Max(1, packetFrames + delta);
                WriteResampled(packet, packetFrames, targetFrames);
                smoothedDriftFrames -= (targetFrames - packetFrames);
            }
            else
            {
                WriteRaw(packet, 0, packetFrames);
            }
        }

        MaybeFlush(packet.At100ns);
    }

    private void WriteRaw(Packet packet, int startFrame, int frameCount)
    {
        var byteCount = frameCount * format.BlockAlign;
        if (packet.Silent) WriteSilence(byteCount);
        else writer.Write(packet.Data, startFrame * format.BlockAlign, byteCount);
        framesWritten += frameCount;
    }

    private void WriteResampled(Packet packet, int sourceFrames, int targetFrames)
    {
        if (sourceFrames == targetFrames)
        {
            WriteRaw(packet, 0, sourceFrames);
            return;
        }
        var blockAlign = format.BlockAlign;
        if (format.Encoding != WaveFormatEncoding.IeeeFloat || format.BitsPerSample != 32 || sourceFrames < 2)
        {
            if (targetFrames > sourceFrames)
            {
                WriteSilence((targetFrames - sourceFrames) * blockAlign);
                framesWritten += targetFrames - sourceFrames;
                WriteRaw(packet, 0, sourceFrames);
            }
            else
            {
                WriteRaw(packet, sourceFrames - targetFrames, targetFrames);
            }
            return;
        }

        var channels = format.Channels;
        var outBytes = targetFrames * blockAlign;
        var rented = System.Buffers.ArrayPool<byte>.Shared.Rent(outBytes);
        try
        {
            var src = MemoryMarshal.Cast<byte, float>(packet.Data.AsSpan(0, sourceFrames * blockAlign));
            var dst = MemoryMarshal.Cast<byte, float>(rented.AsSpan(0, outBytes));
            var scale = targetFrames > 1 ? (double)(sourceFrames - 1) / (targetFrames - 1) : 0.0;
            for (var i = 0; i < targetFrames; i++)
            {
                var pos = i * scale;
                var idx0 = (int)pos;
                var idx1 = Math.Min(idx0 + 1, sourceFrames - 1);
                var frac = (float)(pos - idx0);
                var s0 = idx0 * channels;
                var s1 = idx1 * channels;
                var d = i * channels;
                for (var ch = 0; ch < channels; ch++)
                    dst[d + ch] = src[s0 + ch] + (src[s1 + ch] - src[s0 + ch]) * frac;
            }
            writer.Write(rented, 0, outBytes);
            framesWritten += targetFrames;
        }
        finally
        {
            System.Buffers.ArrayPool<byte>.Shared.Return(rented);
        }
    }

    private void MaybeFlush(long at100ns)
    {
        // Flush rewrites the header's lengths, so a crash leaves a file every
        // reader can open with all but the last few seconds in it.
        if (at100ns - lastFlush100ns > TimeSpan.FromSeconds(5).Ticks)
        {
            writer.Flush();
            lastFlush100ns = at100ns;
        }
    }

    private void WriteSilence(long bytes)
    {
        while (bytes > 0)
        {
            var piece = (int)Math.Min(bytes, zeros.Length);
            writer.Write(zeros, 0, piece);
            bytes -= piece;
        }
    }

    public void Dispose()
    {
        packets.Writer.TryComplete();
        try
        {
            drain.Wait(TimeSpan.FromSeconds(30));
        }
        catch (AggregateException)
        {
            // Nothing may stop the file being closed below; an open handle would
            // keep the track locked until the app exits.
        }
        lock (gate)
        {
            writer.Dispose();
        }
    }
}
