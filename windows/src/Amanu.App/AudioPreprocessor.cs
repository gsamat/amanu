using System.IO;
using Amanu.Core.Processing;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace Amanu.App;

public static class AudioPreprocessor
{
    public sealed record ContextChunk(string Path, long OffsetMs, long StartMs, long EndMs);

    /// <summary>Bound Parakeet's attention memory while retaining context on each side of a cut.</summary>
    public static IReadOnlyList<ContextChunk> SplitWithContext(string wave, string directory, int seconds, int contextSeconds)
    {
        if (seconds <= 0 || contextSeconds < 0) throw new ArgumentOutOfRangeException(nameof(seconds));
        using var reader = new WaveFileReader(wave);
        var format = reader.WaveFormat;
        var coreBytes = checked(format.AverageBytesPerSecond * seconds);
        var contextBytes = checked(format.AverageBytesPerSecond * contextSeconds);
        var buffer = new byte[checked(coreBytes + 2 * contextBytes)];
        var result = new List<ContextChunk>();
        for (long start = 0; start < reader.Length; start += coreBytes)
        {
            var end = Math.Min(reader.Length, start + coreBytes);
            var from = Math.Max(0, start - contextBytes);
            var through = Math.Min(reader.Length, end + contextBytes);
            reader.Position = from;
            var path = Path.Combine(directory, $"context-{result.Count:0000}.wav");
            using (var writer = new WaveFileWriter(path, format))
            {
                var remaining = through - from;
                while (remaining > 0)
                {
                    var read = reader.Read(buffer, 0, (int)Math.Min(buffer.Length, remaining));
                    if (read == 0) throw new EndOfStreamException("Audio ended before its declared length.");
                    writer.Write(buffer, 0, read);
                    remaining -= read;
                }
            }
            result.Add(new ContextChunk(path, from * 1000 / format.AverageBytesPerSecond,
                start * 1000 / format.AverageBytesPerSecond, end * 1000 / format.AverageBytesPerSecond));
        }
        return result;
    }

    public static int DurationSeconds(string source)
    {
        try
        {
            using var reader = new AudioFileReader(source);
            return Math.Max(0, (int)Math.Round(reader.TotalTime.TotalSeconds));
        }
        catch (Exception exception) when (exception is IOException or InvalidDataException or FormatException or System.Runtime.InteropServices.COMException)
        {
            return 0;
        }
    }

    /// <summary>Below −60 dBFS: digital silence / muted input, matching macOS.</summary>
    public const float SilenceCeiling = 0.001f;

    /// <summary>Below −56.5 dBFS RMS: muted mic / room tone floor for filtering hallucinated mic segments (#48).</summary>
    public const float MicSegmentRmsFloor = 0.0015f;

    /// <summary>
    /// True when every sample in <paramref name="path"/> stays under <paramref name="ceiling"/>.
    /// Fails open (returns false) if the file cannot be read.
    /// </summary>
    public static bool HoldsOnlySilence(string? path, float ceiling = SilenceCeiling)
    {
        if (path is null || !File.Exists(path)) return false;
        try
        {
            using var reader = new AudioFileReader(path);
            if (reader.Length == 0) return true;
            ISampleProvider samples = reader;
            var buffer = new float[reader.WaveFormat.SampleRate * Math.Max(1, reader.WaveFormat.Channels)];
            int read;
            while ((read = samples.Read(buffer.AsSpan())) > 0)
            {
                for (var i = 0; i < read; i++)
                {
                    if (MathF.Abs(buffer[i]) >= ceiling) return false;
                }
            }
            return true;
        }
        catch (Exception exception) when (exception is IOException or InvalidDataException or FormatException or System.Runtime.InteropServices.COMException)
        {
            return false;
        }
    }

    /// <summary>
    /// Drop <c>me</c> segments whose microphone audio over that span stayed below
    /// <paramref name="rmsFloor"/> (e.g. subtitle-credit hallucinations during muted stretches, #48).
    /// Remote (<c>them</c>) segments are never touched. Fails open if the audio cannot be read.
    /// </summary>
    public static IReadOnlyList<TranscriptSegment> DropSilentMicSegments(
        IReadOnlyList<TranscriptSegment> segments,
        string micAudioPath,
        int channel = -1,
        float rmsFloor = MicSegmentRmsFloor)
    {
        static bool IsMic(string? speaker) =>
            speaker is not null && (speaker.Equals(SpeakerLabels.Me, StringComparison.OrdinalIgnoreCase)
                || speaker.StartsWith(SpeakerLabels.Me + " ", StringComparison.OrdinalIgnoreCase));

        if (!segments.Any(segment => IsMic(segment.Speaker))) return segments;
        var buckets = ReadRmsBuckets(micAudioPath, channel);
        if (buckets is null || buckets.Count == 0) return segments;

        const int bucketMs = 100;
        const long paddingMs = 150;
        var kept = new List<TranscriptSegment>(segments.Count);
        foreach (var segment in segments)
        {
            if (!IsMic(segment.Speaker))
            {
                kept.Add(segment);
                continue;
            }
            var startMs = Math.Max(0, segment.StartMs - paddingMs);
            var endMs = Math.Max(startMs, segment.EndMs + paddingMs);
            var first = (int)Math.Clamp(startMs / bucketMs, 0, buckets.Count);
            var last = (int)Math.Clamp(endMs / bucketMs, -1, buckets.Count - 1);
            if (first > last || first >= buckets.Count) continue;
            float loudest = 0;
            for (var i = first; i <= last; i++) loudest = MathF.Max(loudest, buckets[i]);
            if (loudest >= rmsFloor) kept.Add(segment);
        }
        return kept;
    }

    private static List<float>? ReadRmsBuckets(string path, int selectedChannel)
    {
        if (!File.Exists(path)) return null;
        try
        {
            using var reader = new AudioFileReader(path);
            var channels = reader.WaveFormat.Channels;
            if (channels <= 0 || (selectedChannel >= 0 && selectedChannel >= channels)) return null;
            ISampleProvider samples = reader;
            var framesPerBucket = Math.Max(1, reader.WaveFormat.SampleRate / 10);
            var buffer = new float[framesPerBucket * channels * 10];
            var buckets = new List<float>();
            double carrySquares = 0;
            var carryFrames = 0;
            int read;
            while ((read = samples.Read(buffer.AsSpan())) > 0)
            {
                var frames = read / channels;
                for (var frame = 0; frame < frames; frame++)
                {
                    float sample;
                    if (selectedChannel >= 0) sample = buffer[frame * channels + selectedChannel];
                    else if (channels == 1) sample = buffer[frame];
                    else
                    {
                        float sum = 0;
                        for (var ch = 0; ch < channels; ch++) sum += buffer[frame * channels + ch];
                        sample = sum / channels;
                    }
                    carrySquares += sample * sample;
                    carryFrames++;
                    if (carryFrames == framesPerBucket)
                    {
                        buckets.Add(MathF.Sqrt((float)(carrySquares / framesPerBucket)));
                        carrySquares = 0;
                        carryFrames = 0;
                    }
                }
            }
            if (carryFrames > 0) buckets.Add(MathF.Sqrt((float)(carrySquares / carryFrames)));
            return buckets;
        }
        catch (Exception exception) when (exception is IOException or InvalidDataException or FormatException or System.Runtime.InteropServices.COMException)
        {
            return null;
        }
    }

    /// <summary>
    /// Whether a track delivered anything. A device that never produced a buffer
    /// leaves a WAV with a header and no samples; that side is silent, and the
    /// session goes on with the other one.
    /// </summary>
    public static bool HasSamples(string? path)
    {
        if (path is null || !File.Exists(path) || new FileInfo(path).Length <= 64) return false;
        try
        {
            using var reader = new WaveFileReader(path);
            return reader.Length > reader.WaveFormat.BlockAlign * 160;
        }
        catch (Exception exception) when (exception is IOException or InvalidDataException or FormatException)
        {
            // A track whose header was never finished — Amanu killed mid-recording —
            // still has its samples; the readers downstream repair what they can.
            return new FileInfo(path).Length > 1024;
        }
    }

    /// <summary>
    /// Makes a WAV whose writer never finished — Amanu killed or the power cut
    /// mid-meeting — say how long it really is, so the samples after the last
    /// header update are not lost to every reader.
    /// </summary>
    public static void RepairHeader(string path)
    {
        if (!File.Exists(path)) return;
        using var stream = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
        using var reader = new BinaryReader(stream);
        using var writer = new BinaryWriter(stream);
        if (stream.Length < 44) return;
        var riff = new string(reader.ReadChars(4));
        if (riff != "RIFF" && riff != "RF64") return;
        stream.Position = 12;
        var blockAlign = 1;
        var factSizePosition = -1L;
        // Rf64WaveWriter reserves a 28-byte chunk here, so its tracks can always be described as RF64.
        var reserved = false;
        while (stream.Position + 8 <= stream.Length)
        {
            var id = new string(reader.ReadChars(4));
            var sizePosition = stream.Position;
            var size = reader.ReadUInt32();
            if (sizePosition == 16 && id is "JUNK" or "ds64" && size == Rf64WaveWriter.Ds64Length) reserved = true;
            if (id == "fmt " && size >= 14)
            {
                stream.Position = sizePosition + 4 + 12;
                blockAlign = Math.Max(1, (int)reader.ReadUInt16());
            }
            if (id == "fact" && size >= 4) factSizePosition = sizePosition + 4;
            if (id == "data" && reserved)
            {
                // Whole frames only, and past 4 GB too: the header rolls over to RF64 if it has to.
                var data = stream.Length - (sizePosition + 4);
                Rf64WaveWriter.WriteSizes(writer, sizePosition, factSizePosition, data - data % blockAlign, blockAlign);
                return;
            }
            if (id == "data")
            {
                // Whole frames only: a write cut off mid-frame leaves a tail no reader wants.
                var remaining = Math.Min(uint.MaxValue - 8, stream.Length - (sizePosition + 4));
                var actual = (uint)(remaining - remaining % blockAlign);
                if (actual == size) return;
                stream.Position = sizePosition;
                writer.Write(actual);
                stream.Position = 4;
                writer.Write((uint)Math.Min(uint.MaxValue, stream.Length - 8));
                return;
            }
            stream.Position = sizePosition + 4 + size + (size % 2);
        }
    }

    public static void ConvertToMono16k(string source, string destination)
    {
        using var reader = new AudioFileReader(source);
        WaveFileWriter.CreateWaveFile16(destination, Mono16k(reader));
    }

    /// <summary>
    /// A 16 kHz track cut into pieces of at most <paramref name="seconds"/>, as
    /// `chunk-0000.wav`, `chunk-0001.wav`… in <paramref name="directory"/>, each with
    /// where it starts and ends in the track.
    /// </summary>
    public static IReadOnlyList<(string Path, long StartMs, long EndMs)> Split(string wave, string directory, int seconds)
    {
        using var reader = new WaveFileReader(wave);
        var format = reader.WaveFormat;
        var bytesPerChunk = format.AverageBytesPerSecond * seconds / format.BlockAlign * format.BlockAlign;
        var buffer = new byte[bytesPerChunk];
        var pieces = new List<(string, long, long)>();
        long bytesBefore = 0;
        int read;
        while ((read = reader.Read(buffer, 0, buffer.Length)) > 0)
        {
            var path = Path.Combine(directory, $"chunk-{pieces.Count:0000}.wav");
            using (var writer = new WaveFileWriter(path, format)) writer.Write(buffer, 0, read);
            var start = bytesBefore * 1000 / format.AverageBytesPerSecond;
            bytesBefore += read;
            pieces.Add((path, start, bytesBefore * 1000 / format.AverageBytesPerSecond));
        }
        return pieces;
    }

    private static ISampleProvider Mono16k(ISampleProvider samples)
    {
        if (samples.WaveFormat.Channels == 2)
            samples = new StereoToMonoSampleProvider(samples) { LeftVolume = 0.5f, RightVolume = 0.5f };
        else if (samples.WaveFormat.Channels > 2)
        {
            var mono = new MultiplexingSampleProvider([samples], 1);
            mono.ConnectInputToOutput(0, 0);
            samples = mono;
        }
        if (samples.WaveFormat.SampleRate != 16_000)
            samples = new WdlResamplingSampleProvider(samples, 16_000);
        return samples;
    }

    /// <summary>
    /// Mic on the left, the call on the right, each moved by its start offset so
    /// the two line up. Both sides of a stereo call track are kept — mixed to one
    /// channel, never the left alone — and a missing side is silence of the other
    /// side's length rather than a failure.
    /// </summary>
    public static void CreateAlignedStereo16k(
        string? microphone, string? system, int microphoneOffsetMs, int systemOffsetMs, string destination)
    {
        var micMono = destination + ".mic.wav";
        var systemMono = destination + ".system.wav";
        try
        {
            if (microphone is not null) ConvertToMono16k(microphone, micMono);
            if (system is not null) ConvertToMono16k(system, systemMono);
            using var micReader = microphone is null ? null : new AudioFileReader(micMono);
            using var systemReader = system is null ? null : new AudioFileReader(systemMono);
            var format = WaveFormat.CreateIeeeFloatWaveFormat(16_000, 1);
            var minimum = Math.Min(microphone is null ? systemOffsetMs : microphoneOffsetMs, system is null ? microphoneOffsetMs : systemOffsetMs);
            ISampleProvider Side(AudioFileReader? reader, int offset) => reader is null
                ? new SilenceProvider(format).ToSampleProvider().Take((micReader ?? systemReader)!.TotalTime)
                : new OffsetSampleProvider(reader) { DelayBy = TimeSpan.FromMilliseconds(Math.Max(0, offset - minimum)) };
            var stereo = new MultiplexingSampleProvider([Side(micReader, microphoneOffsetMs), Side(systemReader, systemOffsetMs)], 2);
            stereo.ConnectInputToOutput(0, 0);
            stereo.ConnectInputToOutput(1, 1);
            WaveFileWriter.CreateWaveFile16(destination, stereo);
        }
        finally
        {
            File.Delete(micMono);
            File.Delete(systemMono);
        }
    }

    /// <summary>
    /// Which side each diarized voice was on, from where its words were loudest:
    /// the mic channel or the call channel of the aligned stereo file.
    /// </summary>
    public static IReadOnlyDictionary<string, string> SideByEnergy(string alignedStereo, IReadOnlyList<TranscriptSegment> segments)
    {
        const int frameMs = 100;
        var left = new List<double>();
        var right = new List<double>();
        using (var reader = new AudioFileReader(alignedStereo))
        {
            ISampleProvider samples = reader;
            var frame = reader.WaveFormat.SampleRate * reader.WaveFormat.Channels * frameMs / 1000;
            var buffer = new float[frame];
            int read;
            while ((read = samples.Read(buffer.AsSpan(0, frame))) > 0)
            {
                double l = 0, r = 0;
                for (var index = 0; index + 1 < read; index += 2)
                {
                    l += buffer[index] * buffer[index];
                    r += buffer[index + 1] * buffer[index + 1];
                }
                left.Add(l);
                right.Add(r);
            }
        }
        var totals = new Dictionary<string, (double Mic, double Call)>();
        foreach (var segment in segments)
        {
            var from = (int)Math.Clamp(segment.StartMs / frameMs, 0, left.Count);
            var to = (int)Math.Clamp(segment.EndMs / frameMs + 1, from, left.Count);
            double mic = 0, call = 0;
            for (var index = from; index < to; index++)
            {
                mic += left[index];
                call += right[index];
            }
            var key = segment.Speaker ?? "";
            var current = totals.GetValueOrDefault(key);
            totals[key] = (current.Mic + mic, current.Call + call);
        }
        return totals.ToDictionary(pair => pair.Key,
            pair => pair.Value.Mic > pair.Value.Call ? SpeakerLabels.Me : SpeakerLabels.Them);
    }

    /// <summary>A stereo file's two channels as two mono WAVs.</summary>
    public static void SplitStereo(string source, string left, string right)
    {
        foreach (var (channel, destination) in new[] { (0, left), (1, right) })
        {
            using var reader = new AudioFileReader(source);
            var mono = new MultiplexingSampleProvider([reader], 1);
            mono.ConnectInputToOutput(Math.Min(channel, reader.WaveFormat.Channels - 1), 0);
            WaveFileWriter.CreateWaveFile16(destination, mono);
        }
    }

    public static IReadOnlyList<(string Path, double OffsetSeconds)> SplitWav(string source, string directory, int minutes = 10)
    {
        Directory.CreateDirectory(directory);
        using var reader = new WaveFileReader(source);
        var bytesPerChunk = (long)reader.WaveFormat.AverageBytesPerSecond * minutes * 60;
        bytesPerChunk -= bytesPerChunk % reader.WaveFormat.BlockAlign;
        var parts = new List<(string, double)>();
        var buffer = new byte[reader.WaveFormat.AverageBytesPerSecond];
        var index = 0;
        while (reader.Position < reader.Length)
        {
            var path = Path.Combine(directory, $"part-{index:000}.wav");
            var offset = (double)reader.Position / reader.WaveFormat.AverageBytesPerSecond;
            using var writer = new WaveFileWriter(path, reader.WaveFormat);
            long written = 0;
            while (written < bytesPerChunk)
            {
                var wanted = (int)Math.Min(buffer.Length, bytesPerChunk - written);
                var read = reader.Read(buffer, 0, wanted);
                if (read == 0) break;
                writer.Write(buffer, 0, read);
                written += read;
            }
            parts.Add((path, offset));
            index++;
        }
        return parts;
    }

    /// <summary>
    /// AAC at 48 kHz: Windows' own AAC encoder takes only 44.1 and 48 kHz input,
    /// and refuses the 16 kHz the transcription files are made at.
    /// </summary>
    public static void EncodeAac(string wavePath, string destination)
    {
        using var reader = new WaveFileReader(wavePath);
        var resampled = new WdlResamplingSampleProvider(reader.ToSampleProvider(), 48_000);
        MediaFoundationEncoder.EncodeToAac(new SampleToWaveProvider16(resampled), destination, 128_000);
    }
}
