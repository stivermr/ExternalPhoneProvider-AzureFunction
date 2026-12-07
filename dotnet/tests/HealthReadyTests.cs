using System.Reflection;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Azure.Functions.Worker;
using Xunit;

namespace Epp.Otp.Tests;

public class HealthReadyTests
{
    [Fact]
    public void HealthReadyRegistersAnonymousGetAndHeadOnHealthReadyRoute()
    {
        var method = typeof(HealthReady).GetMethod(nameof(HealthReady.Run));
        Assert.NotNull(method);
        var functionAttr = method!.GetCustomAttribute<FunctionAttribute>();
        Assert.Equal("HealthReady", functionAttr?.Name);

        var reqParam = method.GetParameters()[0];
        var triggerAttr = reqParam.GetCustomAttribute<HttpTriggerAttribute>();
        Assert.NotNull(triggerAttr);
        Assert.Equal(AuthorizationLevel.Anonymous, triggerAttr!.AuthLevel);
        Assert.Equal("health/ready", triggerAttr.Route);
        Assert.Equal(new[] { "get", "head" }, triggerAttr.Methods);
    }

    [Fact]
    public void GetAndHeadReturn200WithNoStoreWhenRsaPrivateKeyIsUsable()
    {
        using var rsa = RSA.Create(2048);
        var request = new CertificateRequest(
            "CN=EPP-test", rsa, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        using var certificate = request.CreateSelfSigned(
            DateTimeOffset.UtcNow.AddMinutes(-1), DateTimeOffset.UtcNow.AddDays(1));
        var publicPem = certificate.ExportCertificatePem();
        var privatePem = rsa.ExportPkcs8PrivateKeyPem();
        var bundle = $"{publicPem}\n{privatePem}";
        var variants = new[]
        {
            privatePem,
            Convert.ToBase64String(Encoding.UTF8.GetBytes(privatePem)),
            bundle,
            Convert.ToBase64String(Encoding.UTF8.GetBytes(bundle)),
        };

        var env = new TestEnv();
        var function = new HealthReady(new JweDecryptor(env));

        foreach (var value in variants)
        {
            env["EPP_DECRYPTION_KEY_PEM"] = value;

            var getContext = new DefaultHttpContext();
            getContext.Request.Method = HttpMethods.Get;
            var getResult = Assert.IsType<ObjectResult>(function.Run(getContext.Request));
            Assert.Equal(StatusCodes.Status200OK, getResult.StatusCode);
            Assert.Equal("no-store", getContext.Response.Headers.CacheControl.ToString());
            var json = JsonSerializer.Serialize(getResult.Value);
            Assert.Equal("{\"status\":\"ready\"}", json);
            Assert.DoesNotContain("BEGIN", json, StringComparison.Ordinal);
            Assert.DoesNotContain("PRIVATE", json, StringComparison.Ordinal);

            var headContext = new DefaultHttpContext();
            headContext.Request.Method = HttpMethods.Head;
            var headResult = Assert.IsType<StatusCodeResult>(function.Run(headContext.Request));
            Assert.Equal(StatusCodes.Status200OK, headResult.StatusCode);
            Assert.Equal("no-store", headContext.Response.Headers.CacheControl.ToString());
        }
    }

    [Fact]
    public void GetAndHeadReturnGeneric503WhenDecryptionKeyIsMissingOrUnusable()
    {
        using var rsa = RSA.Create(2048);
        using var ecdsa = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var invalidValues = new string?[]
        {
            null,
            "",
            "   ",
            "not-a-pem-or-valid-key",
            rsa.ExportSubjectPublicKeyInfoPem(),
            ecdsa.ExportPkcs8PrivateKeyPem(),
        };

        var env = new TestEnv();
        var function = new HealthReady(new JweDecryptor(env));

        foreach (var value in invalidValues)
        {
            env["EPP_DECRYPTION_KEY_PEM"] = value;

            var getContext = new DefaultHttpContext();
            getContext.Request.Method = HttpMethods.Get;
            var getResult = Assert.IsType<ObjectResult>(function.Run(getContext.Request));
            Assert.Equal(StatusCodes.Status503ServiceUnavailable, getResult.StatusCode);
            Assert.Equal("no-store", getContext.Response.Headers.CacheControl.ToString());
            Assert.Equal("{\"status\":\"unavailable\"}", JsonSerializer.Serialize(getResult.Value));

            var headContext = new DefaultHttpContext();
            headContext.Request.Method = HttpMethods.Head;
            var headResult = Assert.IsType<StatusCodeResult>(function.Run(headContext.Request));
            Assert.Equal(StatusCodes.Status503ServiceUnavailable, headResult.StatusCode);
            Assert.Equal("no-store", headContext.Response.Headers.CacheControl.ToString());
        }
    }
}
