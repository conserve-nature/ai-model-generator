require "../services/job_service"

# Org-scoped model-generation jobs.
# NOTE: named GenerationJobs to avoid colliding with the App::Jobs background-job module.
class App::GenerationJobs < App::Base
  base "/organizations/:org_id/jobs"

  @[AC::Route::Filter(:before_action)]
  private def authenticate
    require_auth!
  end

  @[AC::Route::Filter(:before_action)]
  private def find_organization(org_id : String)
    org = Models::Organization.find!(UUID.new(org_id))
    require_organization_access!(org)
    @current_org = org
  end

  getter! current_org : Models::Organization

  @[AC::Route::Filter(:before_action, only: [:show, :confirm, :cancel, :artifact, :logs])]
  private def find_job(id : String)
    @current_job = Models::GenerationJob.find_by(id: UUID.new(id), organization_id: current_org.id)
  end

  getter! current_job : Models::GenerationJob

  # List the org's jobs (newest first)
  @[AC::Route::GET("/")]
  def index : Array(Models::GenerationJob)
    Models::GenerationJob.where(organization_id: current_org.id).order(created_at: :desc).to_a
  end

  @[AC::Route::GET("/:id")]
  def show : Models::GenerationJob
    current_job
  end

  # Create a job and return an estimate (state => AwaitingPayment)
  @[AC::Route::POST("/", body: :params, status_code: HTTP::Status::CREATED)]
  def create(params : CreateJobParams) : Models::GenerationJob
    create_params = Services::JobService::CreateParams.new(
      cvat_connection_id: UUID.new(params.cvat_connection_id),
      cvat_project_id: params.cvat_project_id,
      docker_image_id: UUID.new(params.docker_image_id),
      instance_type: params.instance_type
    )
    job = Services::JobService.create_and_estimate(current_org, current_user.not_nil!.id, create_params)
    audit_log(Models::AuditLog::Actions::CREATE, "generation_job", job.id, current_org)
    job
  rescue ex : Services::JobService::JobError
    raise Error::BadRequest.new(ex.message || "Could not create job")
  end

  # Confirm: authorize payment and queue for processing
  @[AC::Route::POST("/:id/confirm")]
  def confirm : Models::GenerationJob
    require_permission!(current_org, Permissions::User)
    Services::JobService.confirm(current_job)
  rescue ex : Services::JobService::JobError
    raise Error::BadRequest.new(ex.message || "Could not confirm job")
  end

  @[AC::Route::POST("/:id/cancel")]
  def cancel : Models::GenerationJob
    Services::JobService.cancel(current_job)
  rescue ex : Services::JobService::JobError
    raise Error::BadRequest.new(ex.message || "Could not cancel job")
  end

  record ArtifactResponse, download_url : String, object_key : String do
    include JSON::Serializable
  end

  # Pre-signed download URL for the generated model
  @[AC::Route::GET("/:id/artifact")]
  def artifact : ArtifactResponse
    job = current_job
    raise Error::NotFound.new("Job has not produced an artifact") unless job.state.succeeded?
    url = Services::JobService.download_url(job)
    artifact = Models::ModelArtifact.find_by(generation_job_id: job.id)
    ArtifactResponse.new(url, artifact.object_key)
  rescue ex : Services::JobService::JobError
    raise Error::NotFound.new(ex.message || "No artifact")
  end

  record LogsResponse, logs : String? do
    include JSON::Serializable
  end

  @[AC::Route::GET("/:id/logs")]
  def logs : LogsResponse
    ref = current_job.provider_ref
    LogsResponse.new(ref ? Services::Compute.provider.logs(ref) : nil)
  end

  class CreateJobParams
    include JSON::Serializable
    include HTTP::Params::Serializable

    property cvat_connection_id : String
    property cvat_project_id : Int64
    property docker_image_id : String
    property instance_type : String?
  end
end
