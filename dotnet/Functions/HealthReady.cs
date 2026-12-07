using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Azure.Functions.Worker;

namespace Epp.Otp;

public sealed class HealthReady
{
    private readonly JweDecryptor _decryptor;

    public HealthReady(JweDecryptor decryptor) => _decryptor = decryptor;

    // Anonymous at the Functions layer; Easy Auth excludes this path only when Front Door origin restrictions are active.
    [Function("HealthReady")]
    public IActionResult Run(
        [HttpTrigger(AuthorizationLevel.Anonymous, "get", "head", Route = "health/ready")] HttpRequest req)
    {
        bool ready;
        try
        {
            _decryptor.VerifyPrivateKey();
            ready = true;
        }
        catch
        {
            ready = false;
        }

        var statusCode = ready ? StatusCodes.Status200OK : StatusCodes.Status503ServiceUnavailable;
        req.HttpContext.Response.Headers.CacheControl = "no-store";
        if (HttpMethods.IsHead(req.Method))
            return new StatusCodeResult(statusCode);

        return new ObjectResult(new { status = ready ? "ready" : "unavailable" })
        {
            StatusCode = statusCode,
        };
    }
}
