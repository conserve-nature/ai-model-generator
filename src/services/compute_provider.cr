require "uuid"

module App::Services
  # Everything a provider needs to run one generation job. The `env` hash is the
  # shared docker-image argument contract (CVAT_BASE_URL, CVAT_TOKEN,
  # CVAT_PROJECT_ID, OUTPUT_UPLOAD_URL, OUTPUT_FORMAT, WORK_DIR, JOB_ID).
  struct JobSpec
    getter job_id : UUID
    getter org_id : UUID
    getter image_ref : String
    getter instance_type : String
    getter storage_gb : Int32
    getter env : Hash(String, String)
    getter registry_username : String?
    getter registry_password : String?

    def initialize(
      @job_id, @org_id, @image_ref, @instance_type, @storage_gb, @env,
      @registry_username = nil, @registry_password = nil,
    )
    end
  end

  # Provider-neutral lifecycle states.
  enum ComputeState
    Pending
    Provisioning
    Running
    Succeeded
    Failed
  end

  # Result of polling a launched job. started_at/stopped_at come from the
  # provider's authoritative wall-clock and drive billing.
  struct ComputeStatus
    getter state : ComputeState
    getter started_at : Time?
    getter stopped_at : Time?
    getter error : String?

    def initialize(@state, @started_at = nil, @stopped_at = nil, @error = nil)
    end
  end

  # Cloud-agnostic compute orchestration. Mirrors the PaymentProvider pattern so
  # AWS (ECS-on-EC2 GPU) and Azure can be swapped behind one interface.
  abstract class ComputeProvider
    abstract def provider_key : String
    # Launch the job, returning a provider reference (e.g. ECS task ARN).
    abstract def launch(spec : JobSpec) : String
    abstract def poll(ref : String) : ComputeStatus
    abstract def cancel(ref : String) : Bool
    abstract def logs(ref : String) : String?
  end
end
