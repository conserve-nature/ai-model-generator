# Org-scoped private-registry pull secrets (Manager+). The credential is write-only.
class App::RegistryCredentials < App::Base
  base "/organizations/:org_id/registry-credentials"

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

  @[AC::Route::Filter(:before_action, only: [:show, :update, :destroy])]
  private def find_credential(id : String)
    @current_credential = Models::RegistryCredential.find_by(id: UUID.new(id), organization_id: current_org.id)
  end

  getter! current_credential : Models::RegistryCredential

  @[AC::Route::GET("/")]
  def index : Array(Models::RegistryCredential)
    Models::RegistryCredential.where(organization_id: current_org.id).to_a
  end

  @[AC::Route::GET("/:id")]
  def show : Models::RegistryCredential
    current_credential
  end

  @[AC::Route::POST("/", body: :params, status_code: HTTP::Status::CREATED)]
  def create(params : CredentialParams) : Models::RegistryCredential
    raise Error::BadRequest.new("credential is required") unless credential = params.credential
    cred = Models::RegistryCredential.new(
      organization_id: current_org.id,
      name: params.name,
      registry: params.registry,
      username: params.username
    )
    cred.credential = credential
    raise Error::ModelValidation.new(cred.errors) unless cred.save
    audit_log(Models::AuditLog::Actions::CREATE, "registry_credential", cred.id, current_org)
    cred
  end

  @[AC::Route::PATCH("/:id", body: :params)]
  @[AC::Route::PUT("/:id", body: :params)]
  def update(params : CredentialParams) : Models::RegistryCredential
    cred = current_credential
    cred.name = params.name
    cred.registry = params.registry
    cred.username = params.username
    if credential = params.credential
      cred.credential = credential
    end
    raise Error::ModelValidation.new(cred.errors) unless cred.save
    audit_log(Models::AuditLog::Actions::UPDATE, "registry_credential", cred.id, current_org)
    cred
  end

  @[AC::Route::DELETE("/:id", status_code: HTTP::Status::ACCEPTED)]
  def destroy : Nil
    id = current_credential.id
    current_credential.destroy
    audit_log(Models::AuditLog::Actions::DELETE, "registry_credential", id, current_org)
  end

  class CredentialParams
    include JSON::Serializable
    include HTTP::Params::Serializable

    property name : String
    property registry : String
    property username : String
    property credential : String?
  end
end
