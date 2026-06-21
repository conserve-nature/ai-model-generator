# System-admin management of GLOBAL docker images (organization_id == nil),
# available to every organization.
class App::AdminDockerImages < App::Base
  base "/admin/docker-images"

  @[AC::Route::Filter(:before_action)]
  private def authenticate
    require_auth!
  end

  @[AC::Route::Filter(:before_action)]
  private def require_sys_admin
    raise Error::Forbidden.new("System administrator access required") unless current_user.try(&.sys_admin?)
  end

  @[AC::Route::GET("/")]
  def index : Array(Models::DockerImage)
    Models::DockerImage.where(organization_id: nil).to_a
  end

  @[AC::Route::POST("/", body: :params, status_code: HTTP::Status::CREATED)]
  def create(params : App::DockerImages::DockerImageParams) : Models::DockerImage
    profile = Models::DeviceProfile.find!(UUID.new(params.device_profile_id))
    image = Models::DockerImage.new(
      organization_id: nil,
      device_profile_id: profile.id,
      name: params.name,
      image_ref: params.image_ref,
      default_instance_type: params.default_instance_type,
      min_gpu_memory_mb: params.min_gpu_memory_mb,
      enabled: params.enabled.nil? ? true : params.enabled.not_nil!
    )
    raise Error::ModelValidation.new(image.errors) unless image.save
    audit_log(Models::AuditLog::Actions::CREATE, "docker_image", image.id)
    image
  end

  @[AC::Route::PATCH("/:id", body: :params)]
  @[AC::Route::PUT("/:id", body: :params)]
  def update(id : String, params : App::DockerImages::DockerImageParams) : Models::DockerImage
    image = global_image(id)
    image.device_profile_id = UUID.new(params.device_profile_id)
    image.name = params.name
    image.image_ref = params.image_ref
    image.default_instance_type = params.default_instance_type
    image.min_gpu_memory_mb = params.min_gpu_memory_mb
    image.enabled = params.enabled.nil? ? image.enabled : params.enabled.not_nil!
    raise Error::ModelValidation.new(image.errors) unless image.save
    audit_log(Models::AuditLog::Actions::UPDATE, "docker_image", image.id)
    image
  end

  @[AC::Route::DELETE("/:id", status_code: HTTP::Status::ACCEPTED)]
  def destroy(id : String) : Nil
    image = global_image(id)
    image_id = image.id
    image.destroy
    audit_log(Models::AuditLog::Actions::DELETE, "docker_image", image_id)
  end

  private def global_image(id : String) : Models::DockerImage
    image = Models::DockerImage.find!(UUID.new(id))
    raise Error::NotFound.new("Global image not found") unless image.global?
    image
  end
end
