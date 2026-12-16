using Amanu.App;
using Xunit;

namespace Amanu.Live.Tests;

public sealed class AiReportTests
{
    [Fact]
    public void Report_opens_only_a_private_address_and_fixed_subject()
    {
        Assert.Equal("mailto:s@samat.me?subject=Amanu%20Windows%20-%20AI%20content%20report",
            RecordingsWindow.ReportUri);
    }
}
