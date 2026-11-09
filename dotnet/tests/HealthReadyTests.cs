using System.Security.Cryptography;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Xunit;

namespace Epp.Otp.Tests;

public class HealthReadyTests
{
    [Fact]
    public void ReadinessRequiresUsablePrivateKeyAndDisablesCaching()
    {
        using var rsa = RSA.Create(2048);
        var env = new TestEnv
        {
            ["EPP_DECRYPTION_KEY_PEM"] = rsa.ExportPkcs8PrivateKeyPem(),
        };
        var function = new HealthReady(new JweDecryptor(env));
        var context = new DefaultHttpContext();

        var ready = function.Run(context.Request);

        Assert.Equal(StatusCodes.Status200OK, Assert.IsType<StatusCodeResult>(ready).StatusCode);
        Assert.Equal("no-store", context.Response.Headers.CacheControl);

        env["EPP_DECRYPTION_KEY_PEM"] = "not a private key";
        context = new DefaultHttpContext();
        var notReady = new HealthReady(new JweDecryptor(env)).Run(context.Request);
        Assert.Equal(StatusCodes.Status503ServiceUnavailable, Assert.IsType<StatusCodeResult>(notReady).StatusCode);
        Assert.Equal("no-store", context.Response.Headers.CacheControl);
    }
}
