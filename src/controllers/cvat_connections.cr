require "../services/cvat_service"

# Org-scoped CRUD for CVAT connections, plus test/list/estimate helpers.
class App::CvatConnections < App::Base
  base "/organizations/:org_id/cvat-connections"

  # Filters
  ###############################################################################################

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

  # Mutations require Manager+, reads only require membership (handled above).
  @[AC::Route::Filter(:before_action, only: [:create, :update, :destroy, :test])]
  private def require_manager
    require_permission!(current_org, Permissions::Manager)
  end

  @[AC::Route::Filter(:before_action, only: [:show, :update, :destroy, :test, :projects, :estimate])]
  private def find_connection(id : String)
    @current_connection = Models::CvatConnection.find_by(id: UUID.new(id), organization_id: current_org.id)
  end

  getter! current_connection : Models::CvatConnection

  # Routes
  ###############################################################################################

  # List the org's CVAT connections
  @[AC::Route::GET("/")]
  def index : Array(Models::CvatConnection)
    Models::CvatConnection.where(organization_id: current_org.id).to_a
  end

  # Get a single connection
  @[AC::Route::GET("/:id")]
  def show : Models::CvatConnection
    current_connection
  end

  # Create a connection
  @[AC::Route::POST("/", body: :params, status_code: HTTP::Status::CREATED)]
  def create(params : ConnectionParams) : Models::CvatConnection
    raise Error::BadRequest.new("credential is required") unless credential = params.credential

    conn = Models::CvatConnection.new(
      organization_id: current_org.id,
      name: params.name,
      base_url: params.base_url,
      username: params.username,
      auth_kind: params.parsed_auth_kind
    )
    conn.credential = credential
    raise Error::ModelValidation.new(conn.errors) unless conn.save
    audit_log(Models::AuditLog::Actions::CREATE, "cvat_connection", conn.id, current_org)
    conn
  end

  # Update a connection (credential optional — only re-encrypted if supplied)
  @[AC::Route::PATCH("/:id", body: :params)]
  @[AC::Route::PUT("/:id", body: :params)]
  def update(params : ConnectionParams) : Models::CvatConnection
    conn = current_connection
    conn.name = params.name
    conn.base_url = params.base_url
    conn.username = params.username
    conn.auth_kind = params.parsed_auth_kind
    if credential = params.credential
      conn.credential = credential
    end
    raise Error::ModelValidation.new(conn.errors) unless conn.save
    audit_log(Models::AuditLog::Actions::UPDATE, "cvat_connection", conn.id, current_org)
    conn
  end

  # Delete a connection
  @[AC::Route::DELETE("/:id", status_code: HTTP::Status::ACCEPTED)]
  def destroy : Nil
    id = current_connection.id
    current_connection.destroy
    audit_log(Models::AuditLog::Actions::DELETE, "cvat_connection", id, current_org)
  end

  record TestResult, ok : Bool, last_verified_at : Time? do
    include JSON::Serializable
  end

  # Verify the connection can authenticate against CVAT
  @[AC::Route::POST("/:id/test")]
  def test : TestResult
    conn = current_connection
    ok = Services::CvatService.test_connection(conn)
    if ok
      conn.last_verified_at = Time.utc
      conn.save!
    end
    TestResult.new(ok, conn.last_verified_at)
  end

  # List projects available through this connection
  @[AC::Route::GET("/:id/projects")]
  def projects : Array(CVAT::Project)
    Services::CvatService.projects(current_connection)
  end

  # Estimate dataset size / required scratch storage for a project
  @[AC::Route::GET("/:id/projects/:project_id/estimate")]
  def estimate(project_id : Int64) : Services::CvatService::DatasetEstimate
    Services::CvatService.estimate(current_connection, project_id)
  end

  # Params
  ###############################################################################################

  class ConnectionParams
    include JSON::Serializable
    include HTTP::Params::Serializable

    property name : String
    property base_url : String
    property username : String
    # Plaintext credential — encrypted on save. Optional on update.
    property credential : String?
    property auth_kind : String?

    def parsed_auth_kind : Models::CvatConnection::AuthKind
      if value = auth_kind
        Models::CvatConnection::AuthKind.parse?(value) || Models::CvatConnection::AuthKind::Password
      else
        Models::CvatConnection::AuthKind::Password
      end
    end
  end
end
