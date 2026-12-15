using System.Security.Claims;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using Microsoft.AspNetCore.Authentication;
using Microsoft.Extensions.Options;

namespace FslxPortal.Auth;

/// <summary>
/// Turns the App Service Authentication ("Easy Auth") header X-MS-CLIENT-PRINCIPAL into a ClaimsPrincipal.
/// Easy Auth has already validated the Entra sign-in before the request reaches the app; App Service
/// strips this header from incoming client requests, so it can be trusted here.
/// In Development only, a fake reader can be injected with Auth:DevUser.
/// </summary>
public sealed class EasyAuthHandler : AuthenticationHandler<AuthenticationSchemeOptions>
{
    public const string SchemeName = "EasyAuth";
    public const string ReaderRole = "Portal.Reader";
    public const string OperatorRole = "Portal.Operator";
    private readonly IHostEnvironment _env;
    private readonly IConfiguration _config;

    public EasyAuthHandler(IOptionsMonitor<AuthenticationSchemeOptions> options, ILoggerFactory logger,
        UrlEncoder encoder, IHostEnvironment env, IConfiguration config) : base(options, logger, encoder)
    {
        _env = env;
        _config = config;
    }

    protected override Task<AuthenticateResult> HandleAuthenticateAsync()
    {
        var header = Request.Headers["X-MS-CLIENT-PRINCIPAL"].FirstOrDefault();

        if (string.IsNullOrEmpty(header))
        {
            var devUser = _config["Auth:DevUser"];
            if (_env.IsDevelopment() && !string.IsNullOrEmpty(devUser))
            {
                var dev = new ClaimsIdentity(
                    [new Claim(ClaimTypes.Name, devUser), new Claim("roles", ReaderRole)], SchemeName, ClaimTypes.Name, "roles");
                return Task.FromResult(AuthenticateResult.Success(new AuthenticationTicket(new ClaimsPrincipal(dev), SchemeName)));
            }
            return Task.FromResult(AuthenticateResult.NoResult());
        }

        try
        {
            var json = Encoding.UTF8.GetString(Convert.FromBase64String(header));
            var principal = JsonSerializer.Deserialize<ClientPrincipal>(json, new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
            if (principal?.Claims is null) return Task.FromResult(AuthenticateResult.Fail("Empty client principal"));

            var nameType = string.IsNullOrEmpty(principal.Name_Typ) ? "name" : principal.Name_Typ;
            var roleType = string.IsNullOrEmpty(principal.Role_Typ) || principal.Role_Typ.Contains("identity/claims/role")
                ? "roles" : principal.Role_Typ;

            var claims = principal.Claims.Select(c => new Claim(c.Typ == "http://schemas.microsoft.com/ws/2008/06/identity/claims/role" ? "roles" : c.Typ, c.Val));
            var identity = new ClaimsIdentity(claims, principal.Auth_Typ ?? SchemeName, nameType, roleType);
            return Task.FromResult(AuthenticateResult.Success(new AuthenticationTicket(new ClaimsPrincipal(identity), SchemeName)));
        }
        catch (Exception ex)
        {
            return Task.FromResult(AuthenticateResult.Fail(ex));
        }
    }

    protected override Task HandleChallengeAsync(AuthenticationProperties properties)
    {
        // Easy Auth handles sign-in; if we get here the user is signed in but not assigned, or auth is misconfigured.
        Response.StatusCode = StatusCodes.Status401Unauthorized;
        return Task.CompletedTask;
    }

    private sealed class ClientPrincipal
    {
        public string? Auth_Typ { get; set; }
        public string? Name_Typ { get; set; }
        public string? Role_Typ { get; set; }
        public List<ClientClaim>? Claims { get; set; }
    }

    private sealed class ClientClaim
    {
        public string Typ { get; set; } = "";
        public string Val { get; set; } = "";
    }
}
