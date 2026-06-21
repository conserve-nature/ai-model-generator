require "../models/model_artifact"

module App::Services
  struct ObjectMeta
    getter size_bytes : Int64?
    getter checksum : String?

    def initialize(@size_bytes = nil, @checksum = nil)
    end
  end

  # Object storage for model artifacts. Provides pre-signed PUT (handed to the
  # container) and GET (returned to the user) URLs.
  abstract class StorageProvider
    abstract def provider_key : String
    abstract def storage_enum : App::Models::ModelArtifact::StorageProvider
    abstract def bucket : String
    abstract def presigned_put(key : String, expires : Time::Span) : String
    abstract def presigned_get(key : String, expires : Time::Span) : String
    abstract def head(key : String) : ObjectMeta?

    # Canonical artifact key for a job.
    def artifact_key(org_id : UUID, job_id : UUID, ext : String) : String
      "org/#{org_id}/job/#{job_id}/model.#{ext}"
    end
  end
end
