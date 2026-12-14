using System.IO;
using System.Text.Json;
using Amanu.App;
using Amanu.Core.Processing;
using NAudio.Wave;
using Xunit;

namespace Amanu.Live.Tests;

public sealed class AssemblyAiRequestTests
{
    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public void Requests_enable_code_switching_without_changing_channel_or_language_hints(bool hinted, bool stereo)
    {
        var expected = hinted ? new[] { "ru", "en" } : [];
        var body = AssemblyAiTranscriptionEngine.RequestBody("https://example.test/audio.wav", stereo, expected, null);
        using var document = JsonDocument.Parse(JsonSerializer.Serialize(body));
        var root = document.RootElement;
        Assert.True(root.GetProperty("language_detection").GetBoolean());
        Assert.True(root.GetProperty("speaker_labels").GetBoolean());
        Assert.Equal(stereo, root.TryGetProperty("multichannel", out var multichannel) && multichannel.GetBoolean());
        var options = root.GetProperty("language_detection_options");
        Assert.True(options.GetProperty("code_switching").GetBoolean());
        Assert.False(root.TryGetProperty("language_code", out _));
        if (hinted)
        {
            Assert.Equal(expected, options.GetProperty("expected_languages").EnumerateArray().Select(x => x.GetString()));
            Assert.Equal("ru", options.GetProperty("fallback_language").GetString());
        }
        else Assert.False(options.TryGetProperty("expected_languages", out _));
    }

    [Fact]
    public void HoldsOnlySilence_and_DropSilentMicSegments_filter_muted_stretches_without_dropping_real_speech()
    {
        var directory = Path.Combine(Path.GetTempPath(), "amanu-silence-test-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        try
        {
            var silent = Path.Combine(directory, "silent.wav");
            using (var writer = new WaveFileWriter(silent, WaveFormat.CreateIeeeFloatWaveFormat(16_000, 1)))
                writer.WriteSamples(new float[16_000], 0, 16_000);
            Assert.True(AudioPreprocessor.HoldsOnlySilence(silent));

            // Stereo 16 kHz: ch0 (mic) speaks during 0..1s and is silent 1..4s; ch1 (system) speaks throughout.
            var stereo = Path.Combine(directory, "stereo.wav");
            var samples = new float[16_000 * 4 * 2];
            for (var frame = 0; frame < 16_000 * 4; frame++)
            {
                var t = frame / 16_000.0;
                samples[frame * 2] = t < 1.0 ? 0.1f * MathF.Sin((float)(2 * Math.PI * 440 * t)) : 0f;
                samples[frame * 2 + 1] = 0.1f * MathF.Sin((float)(2 * Math.PI * 330 * t));
            }
            using (var writer = new WaveFileWriter(stereo, WaveFormat.CreateIeeeFloatWaveFormat(16_000, 2)))
                writer.WriteSamples(samples, 0, samples.Length);
            Assert.False(AudioPreprocessor.HoldsOnlySilence(stereo));

            var segments = new[]
            {
                new TranscriptSegment(100, 900, "Привет, я тут", "me"),
                new TranscriptSegment(2_000, 2_800, "Продолжение следует...", "me"),
                new TranscriptSegment(2_900, 3_700, "Редактор субтитров А.Семкин", "me"),
                new TranscriptSegment(1_500, 2_500, "Обсуждаем релиз", "them A"),
                new TranscriptSegment(3_000, 3_800, "Согласен", "them B"),
            };

            var kept = AudioPreprocessor.DropSilentMicSegments(segments, stereo, channel: 0);

            Assert.Equal(["me", "them A", "them B"], kept.Select(s => s.Speaker));
            Assert.Equal(["Привет, я тут", "Обсуждаем релиз", "Согласен"], kept.Select(s => s.Text));
        }
        finally
        {
            Directory.Delete(directory, recursive: true);
        }
    }
}
