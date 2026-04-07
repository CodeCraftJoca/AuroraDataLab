using Amazon.S3;
using Amazon.S3.Model;
using Microsoft.AspNetCore.Builder;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

var builder = WebApplication.CreateBuilder(args);

// adicionar AWS S3 client
builder.Services.AddDefaultAWSOptions(builder.Configuration.GetAWSOptions());
builder.Services.AddAWSService<IAmazonS3>();

var app = builder.Build();

app.MapPost("/upload-request", async (IAmazonS3 s3, HttpRequest req) =>
{
    var bucket = Environment.GetEnvironmentVariable("BUCKET_LANDING") ?? throw new Exception("BUCKET_LANDING missing");
    var key = $"uploads/{Guid.NewGuid()}.csv";
    var request = new GetPreSignedUrlRequest
    {
        BucketName = bucket,
        Key = key,
        Verb = HttpVerb.PUT,
        Expires = DateTime.UtcNow.AddMinutes(15),
        ContentType = "text/csv"
    };
    var url = s3.GetPreSignedURL(request);
    return Results.Ok(new { url, key });
});

app.Run();