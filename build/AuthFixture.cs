using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Linq;
using System.Security.Claims;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web;
using Microsoft.Owin;
using Microsoft.Owin.Builder;
using Microsoft.Owin.Security;
using Microsoft.IdentityModel.Tokens;
using Owin;
#if OIDC
using Microsoft.Owin.Security.OpenIdConnect;
using Sample = WebApp_SAML_to_OIDC.Startup;
#else
using Microsoft.Owin.Security.WsFederation;
using Sample = WebApp_SAML.Startup;
#endif

// Exercise the compiled sample's real Katana stack. Only discovery transport is replaced.
internal class Fixture : HttpMessageHandler, IAppBuilder
{
    readonly AppBuilder app = new AppBuilder();
    readonly string scenario;
    readonly X509Certificate2 certificate;
    string Endpoint { get { return "https://" + scenario + ".invalid/login"; } }
    Fixture(string name)
    {
        scenario = name;
        using (var rsa = new RSACng(2048)) {
            var request = new CertificateRequest("CN=offline fixture", rsa, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
            certificate = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-5), DateTimeOffset.UtcNow.AddHours(1));
        }
    }
    public IDictionary<string, object> Properties { get { return app.Properties; } }
    public object Build(Type t) { return app.Build(t); }
    public IAppBuilder New() { return app.New(); }
    public IAppBuilder Use(object middleware, params object[] args)
    {
        foreach (var arg in args)
        {
#if OIDC
            var options = arg as OpenIdConnectAuthenticationOptions;
#else
            var options = arg as WsFederationAuthenticationOptions;
#endif
            if (options != null) options.BackchannelHttpHandler = this;
        }
        app.Use(middleware, args);
        return this;
    }
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage req, CancellationToken token)
    {
#if OIDC
        if (req.RequestUri.AbsoluteUri == "https://oidc.invalid/keys") {
            var keys = "{\"keys\":[{\"kty\":\"RSA\",\"use\":\"sig\",\"kid\":\"" + certificate.Thumbprint + "\",\"x5c\":[\"" + Convert.ToBase64String(certificate.RawData) + "\"]}]}";
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(keys) });
        }
        Check(req.RequestUri.AbsoluteUri == "https://login.microsoftonline.com/fixture-tenant/.well-known/openid-configuration?appid=fixture-client", "discovery");
        var metadata = "{\"issuer\":\"https://oidc.invalid\",\"jwks_uri\":\"https://oidc.invalid/keys\",\"authorization_endpoint\":\"" + Endpoint + "\"}";
#else
        Check(req.RequestUri.AbsoluteUri == "https://" + scenario + ".invalid/metadata", "discovery");
        var metadata = "<EntityDescriptor xmlns='urn:oasis:names:tc:SAML:2.0:metadata' entityID='urn:fixture:idp'><RoleDescriptor xmlns:xsi='http://www.w3.org/2001/XMLSchema-instance' xmlns:fed='http://docs.oasis-open.org/wsfed/federation/200706' xsi:type='fed:SecurityTokenServiceType' protocolSupportEnumeration='http://docs.oasis-open.org/wsfed/federation/200706'><fed:PassiveRequestorEndpoint><EndpointReference xmlns='http://www.w3.org/2005/08/addressing'><Address>" + Endpoint + "</Address></EndpointReference></fed:PassiveRequestorEndpoint></RoleDescriptor></EntityDescriptor>";
        metadata = metadata.Replace("<fed:PassiveRequestorEndpoint>", "<KeyDescriptor use='signing'><KeyInfo xmlns='http://www.w3.org/2000/09/xmldsig#'><X509Data><X509Certificate>" + Convert.ToBase64String(certificate.RawData) + "</X509Certificate></X509Data></KeyInfo></KeyDescriptor><fed:PassiveRequestorEndpoint>");
#endif
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(metadata) });
    }
    static void Check(bool ok, string step) { if (!ok) throw new InvalidOperationException(step); }
    static OwinContext Request(string path, string body)
    {
        var ctx = new OwinContext();
        var headers = new Stack<Action>();
        ctx.Environment["server.OnSendingHeaders"] = new Action<Action<object>, object>((fn, state) => headers.Push(() => fn(state)));
        ctx.Environment["fixture.FlushHeaders"] = new Action(() => { while (headers.Count > 0) headers.Pop()(); });
        ctx.Request.Scheme = "https";
        ctx.Request.Host = new HostString("localhost:44347");
        ctx.Request.Path = new PathString(path);
        ctx.Request.Method = body == null ? "GET" : "POST";
        ctx.Request.Body = new MemoryStream(Encoding.UTF8.GetBytes(body ?? ""));
        ctx.Response.Body = new MemoryStream();
        if (body != null) ctx.Request.ContentType = "application/x-www-form-urlencoded";
        return ctx;
    }
    void Run()
    {
        Properties["host.AppName"] = "maintenance-fixture";
        new Sample().ConfigureAuth(this);
        app.Run(ctx => {
            if (ctx.Request.Path.Value == "/challenge")
                ctx.Authentication.Challenge(new AuthenticationProperties { RedirectUri = "/" },
#if OIDC
                    OpenIdConnectAuthenticationDefaults.AuthenticationType
#else
                    WsFederationAuthenticationDefaults.AuthenticationType
#endif
                );
            else ctx.Response.StatusCode = 403;
            return Task.FromResult(0);
        });
        var invoke = app.Build<Func<IDictionary<string,object>, Task>>();
        var challenge = Request("/challenge", null);
        invoke(challenge.Environment).GetAwaiter().GetResult();
        ((Action)challenge.Environment["fixture.FlushHeaders"])();
        var location = new Uri(challenge.Response.Headers["Location"]);
        Check(challenge.Response.StatusCode == 302 && location.GetLeftPart(UriPartial.Path) == Endpoint, "challenge destination");
        var q = HttpUtility.ParseQueryString(location.Query);
#if OIDC
        Check(q["client_id"] == "fixture-client" && q["redirect_uri"] == "https://localhost:44347/" && !String.IsNullOrEmpty(q["state"]), "OIDC request");
        var callback = Request("/", "error=access_denied&state=" + HttpUtility.UrlEncode(q["state"]));
#else
        Check(q["wa"] == "wsignin1.0" && q["wtrealm"] == "urn:fixture:" + scenario && q["wreply"] == "https://localhost:44347/", "WS-Fed request");
        var callback = Request("/", "wa=wsignin1.0&wctx=" + HttpUtility.UrlEncode(q["wctx"]) + "&wresult=%3Cinvalid%2F%3E");
#endif
        Console.WriteLine("PASS challenge");
        var descriptor = new SecurityTokenDescriptor {
            Subject = new ClaimsIdentity(new[] { new Claim("sub", "fixture-user") }),
#if OIDC
            SigningCredentials = new X509SigningCredentials(certificate, SecurityAlgorithms.RsaSha256),
#else
            SigningCredentials = new SigningCredentials(new X509SecurityKey(certificate), SecurityAlgorithms.RsaSha256Signature, SecurityAlgorithms.Sha256Digest),
#endif
            IssuedAt = DateTime.UtcNow, NotBefore = DateTime.UtcNow.AddMinutes(-1), Expires = DateTime.UtcNow.AddMinutes(5)
        };
#if OIDC
        descriptor.Subject.AddClaim(new Claim("nonce", q["nonce"]));
        descriptor.Issuer = "https://oidc.invalid";
        descriptor.Audience = q["client_id"];
        var jwt = new System.IdentityModel.Tokens.Jwt.JwtSecurityTokenHandler().CreateEncodedJwt(descriptor);
        var success = Request("/", "id_token=" + jwt + "&state=" + HttpUtility.UrlEncode(q["state"]));
        success.Request.Headers["Cookie"] = String.Join("; ", challenge.Response.Headers.GetValues("Set-Cookie").Select(c => c.Split(';')[0]));
#else
        descriptor.Issuer = "urn:fixture:idp";
        descriptor.Audience = q["wtrealm"];
        var saml = new Microsoft.IdentityModel.Tokens.Saml2.Saml2SecurityTokenHandler();
        var response = "<t:RequestSecurityTokenResponse xmlns:t='http://schemas.xmlsoap.org/ws/2005/02/trust'><t:RequestedSecurityToken>" +
            saml.WriteToken(saml.CreateToken(descriptor)) + "</t:RequestedSecurityToken></t:RequestSecurityTokenResponse>";
        var success = Request("/", "wa=wsignin1.0&wctx=" + HttpUtility.UrlEncode(q["wctx"]) + "&wresult=" + HttpUtility.UrlEncode(response));
#endif
        invoke(success.Environment).GetAwaiter().GetResult();
        ((Action)success.Environment["fixture.FlushHeaders"])();
        Check(success.Response.StatusCode == 302 && success.Response.Headers["Location"] == "/" &&
            success.Response.Headers.GetValues("Set-Cookie").Any(c => c.StartsWith(".AspNet.Cookies=")), "signed callback did not establish session");
        Console.WriteLine("PASS signed-callback");
        try { invoke(callback.Environment).GetAwaiter().GetResult(); }
        catch (Exception ex) when (
#if OIDC
            ex.GetType().Name == "OpenIdConnectProtocolException" && ex.Message.Contains("access_denied")
#else
            ex.GetType().Name == "WsFederationException"
#endif
        ) {
            Check(callback.Response.Headers["Set-Cookie"] == null, "unexpected callback cookie");
            Console.WriteLine("PASS callback-rejection");
            return;
        }
        throw new InvalidOperationException("protocol callback was not rejected as expected");
    }
    static void Main(string[] args) { new Fixture(args[0]).Run(); }
}
