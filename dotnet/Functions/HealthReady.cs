using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Azure.Functions.Worker;

namespace Epp.Otp;

public sealed class HealthReady(JweDecryptor decryptor)
{
    [Function("HealthReady")]
    public IActionResult Run(
        [HttpTrigger(AuthorizationLevel.Anonymous, "get", "head", Route = "health/ready")]
        HttpRequest req)
    {
        req.HttpContext.Response.Headers.CacheControl = "no-store";
        return new StatusCodeResult(decryptor.IsReady() ? StatusCodes.Status200OK : StatusCodes.Status503ServiceUnavailable);
    }
}
