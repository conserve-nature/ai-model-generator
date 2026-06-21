require "../storage_provider"

module App::Services::StorageProviders
  # In-memory/no-op storage for development and tests. Returns placeholder URLs.
  class FakeProvider < App::Services::StorageProvider
    def provider_key : String
      "fake"
    end

    def storage_enum : App::Models::ModelArtifact::StorageProvider
      App::Models::ModelArtifact::StorageProvider::Fake
    end

    def bucket : String
      App::ARTIFACT_BUCKET
    end

    def presigned_put(key : String, expires : Time::Span) : String
      "https://fake-storage.local/#{bucket}/#{key}?op=put&ttl=#{expires.total_seconds.to_i}"
    end

    def presigned_get(key : String, expires : Time::Span) : String
      "https://fake-storage.local/#{bucket}/#{key}?op=get&ttl=#{expires.total_seconds.to_i}"
    end

    def head(key : String) : App::Services::ObjectMeta?
      App::Services::ObjectMeta.new(size_bytes: 0_i64)
    end
  end
end
