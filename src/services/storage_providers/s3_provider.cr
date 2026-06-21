require "http/client"
require "../storage_provider"
require "../aws/sigv4"

module App::Services::StorageProviders
  # S3 artifact storage via pre-signed URLs (SigV4 query signing).
  class S3Provider < App::Services::StorageProvider
    def initialize
      @signer = App::Services::AWS::SigV4.new(App::AWS_ACCESS_KEY_ID, App::AWS_SECRET_ACCESS_KEY, App::AWS_REGION)
    end

    def provider_key : String
      "s3"
    end

    def storage_enum : App::Models::ModelArtifact::StorageProvider
      App::Models::ModelArtifact::StorageProvider::S3
    end

    def bucket : String
      App::ARTIFACT_BUCKET
    end

    def presigned_put(key : String, expires : Time::Span) : String
      @signer.presign_s3("PUT", bucket, key, expires.total_seconds.to_i)
    end

    def presigned_get(key : String, expires : Time::Span) : String
      @signer.presign_s3("GET", bucket, key, expires.total_seconds.to_i)
    end

    def head(key : String) : App::Services::ObjectMeta?
      url = @signer.presign_s3("HEAD", bucket, key, 300)
      response = HTTP::Client.head(url)
      return nil unless response.success?
      size = response.headers["Content-Length"]?.try(&.to_i64?)
      etag = response.headers["ETag"]?
      App::Services::ObjectMeta.new(size, etag)
    rescue
      nil
    end
  end
end
