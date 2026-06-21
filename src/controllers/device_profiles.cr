# Global device-profile catalogue. Anyone authenticated can read published
# profiles; only system admins may create/update/delete.
class App::DeviceProfiles < App::Base
  base "/device-profiles"

  @[AC::Route::Filter(:before_action)]
  private def authenticate
    require_auth!
  end

  @[AC::Route::Filter(:before_action, only: [:create, :update, :destroy])]
  private def require_sys_admin
    raise Error::Forbidden.new("System administrator access required") unless current_user.try(&.sys_admin?)
  end

  @[AC::Route::Filter(:before_action, only: [:show, :update, :destroy, :images])]
  private def find_profile(key : String)
    @current_profile = Models::DeviceProfile.find_by(key: key.downcase)
  end

  getter! current_profile : Models::DeviceProfile

  # List profiles. Sys admins see all; everyone else sees published only.
  @[AC::Route::GET("/")]
  def index : Array(Models::DeviceProfile)
    if current_user.try(&.sys_admin?)
      Models::DeviceProfile.all.to_a
    else
      Models::DeviceProfile.where(published: true).to_a
    end
  end

  @[AC::Route::GET("/:key")]
  def show : Models::DeviceProfile
    profile = current_profile
    if !profile.published && !current_user.try(&.sys_admin?)
      raise Error::NotFound.new("Device profile not found")
    end
    profile
  end

  @[AC::Route::POST("/", body: :profile, status_code: HTTP::Status::CREATED)]
  def create(profile : Models::DeviceProfile) : Models::DeviceProfile
    raise Error::ModelValidation.new(profile.errors) unless profile.save
    audit_log(Models::AuditLog::Actions::CREATE, "device_profile", profile.id)
    profile
  end

  @[AC::Route::PATCH("/:key", body: :profile)]
  @[AC::Route::PUT("/:key", body: :profile)]
  def update(profile : Models::DeviceProfile) : Models::DeviceProfile
    current = current_profile
    current.assign_attributes(profile)
    raise Error::ModelValidation.new(current.errors) unless current.save
    audit_log(Models::AuditLog::Actions::UPDATE, "device_profile", current.id)
    current
  end

  @[AC::Route::DELETE("/:key", status_code: HTTP::Status::ACCEPTED)]
  def destroy : Nil
    id = current_profile.id
    current_profile.destroy
    audit_log(Models::AuditLog::Actions::DELETE, "device_profile", id)
  end

  # Global images that realise this profile
  @[AC::Route::GET("/:key/images")]
  def images : Array(Models::DockerImage)
    Models::DockerImage.where(device_profile_id: current_profile.id, organization_id: nil).to_a
  end
end
