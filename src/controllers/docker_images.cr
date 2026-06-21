# Org-scoped docker image registry. Lists the org's own images plus all global
# (system) images; mutations are limited to the org's own images (Manager+).
class App::DockerImages < App::Base
  base "/organizations/:org_id/docker-images"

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

  @[AC::Route::Filter(:before_action, only: [:create, :update, :destroy])]
  private def require_manager
    require_permission!(current_org, Permissions::Manager)
  end

  # List the org's own images + global images
  @[AC::Route::GET("/")]
  def index : Array(Models::DockerImage)
    Models::DockerImage.visible_to(current_org.id).to_a
  end

  @[AC::Route::GET("/:id")]
  def show(id : String) : Models::DockerImage
    visible_image(id)
  end

  @[AC::Route::POST("/", body: :params, status_code: HTTP::Status::CREATED)]
  def create(params : DockerImageParams) : Models::DockerImage
    profile = Models::DeviceProfile.find!(UUID.new(params.device_profile_id))

    image = Models::DockerImage.new(
      organization_id: current_org.id,
      device_profile_id: profile.id,
      name: params.name,
      image_ref: params.image_ref,
      default_instance_type: params.default_instance_type,
      min_gpu_memory_mb: params.min_gpu_memory_mb,
      enabled: params.enabled.nil? ? true : params.enabled.not_nil!
    )
    if rc = params.registry_credential_id
      image.registry_credential_id = owned_registry_credential(rc).id
    end
    raise Error::ModelValidation.new(image.errors) unless image.save
    audit_log(Models::AuditLog::Actions::CREATE, "docker_image", image.id, current_org)
    image
  end

  @[AC::Route::PATCH("/:id", body: :params)]
  @[AC::Route::PUT("/:id", body: :params)]
  def update(id : String, params : DockerImageParams) : Models::DockerImage
    image = owned_image(id)
    image.device_profile_id = UUID.new(params.device_profile_id)
    image.name = params.name
    image.image_ref = params.image_ref
    image.default_instance_type = params.default_instance_type
    image.min_gpu_memory_mb = params.min_gpu_memory_mb
    image.enabled = params.enabled.nil? ? image.enabled : params.enabled.not_nil!
    image.registry_credential_id = (rc = params.registry_credential_id) ? owned_registry_credential(rc).id : nil
    raise Error::ModelValidation.new(image.errors) unless image.save
    audit_log(Models::AuditLog::Actions::UPDATE, "docker_image", image.id, current_org)
    image
  end

  @[AC::Route::DELETE("/:id", status_code: HTTP::Status::ACCEPTED)]
  def destroy(id : String) : Nil
    image = owned_image(id)
    image_id = image.id
    image.destroy
    audit_log(Models::AuditLog::Actions::DELETE, "docker_image", image_id, current_org)
  end

  # Helpers
  ###############################################################################################

  private def visible_image(id : String) : Models::DockerImage
    image = Models::DockerImage.find!(UUID.new(id))
    unless image.global? || image.organization_id == current_org.id
      raise Error::NotFound.new("Image not found")
    end
    image
  end

  private def owned_image(id : String) : Models::DockerImage
    image = Models::DockerImage.find!(UUID.new(id))
    raise Error::Forbidden.new("Cannot modify a global image") if image.global?
    raise Error::NotFound.new("Image not found") unless image.organization_id == current_org.id
    image
  end

  private def owned_registry_credential(id : String) : Models::RegistryCredential
    Models::RegistryCredential.find_by(id: UUID.new(id), organization_id: current_org.id)
  end

  # Params
  ###############################################################################################

  class DockerImageParams
    include JSON::Serializable
    include HTTP::Params::Serializable

    property device_profile_id : String
    property name : String
    property image_ref : String
    property registry_credential_id : String?
    property default_instance_type : String?
    property min_gpu_memory_mb : Int32?
    property enabled : Bool?
  end
end
