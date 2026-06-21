require "../compute_provider"

module App::Services::ComputeProviders
  # Deterministic in-process simulator for development and tests. "Runs" a job
  # over a short, storage-scaled duration so the full lifecycle and billing can
  # be exercised without any cloud calls.
  class FakeProvider < App::Services::ComputeProvider
    private class Run
      property started_at : Time
      property duration : Time::Span
      property? cancelled : Bool = false

      def initialize(@started_at, @duration)
      end
    end

    @@runs = {} of String => Run

    # Speed factor: seconds of simulated runtime per GB of scratch storage.
    SECONDS_PER_GB    = (ENV["FAKE_COMPUTE_SECONDS_PER_GB"]? || 2).to_i
    PROVISION_SECONDS = 3

    def provider_key : String
      "fake"
    end

    def launch(spec : App::Services::JobSpec) : String
      ref = "fake-#{spec.job_id}"
      gb = spec.storage_gb < 1 ? 1 : spec.storage_gb
      duration = (PROVISION_SECONDS + gb * SECONDS_PER_GB).seconds
      @@runs[ref] = Run.new(Time.utc, duration)
      ref
    end

    def poll(ref : String) : App::Services::ComputeStatus
      run = @@runs[ref]?
      return App::Services::ComputeStatus.new(App::Services::ComputeState::Failed, error: "unknown ref") unless run

      if run.cancelled?
        return App::Services::ComputeStatus.new(App::Services::ComputeState::Failed, run.started_at, Time.utc, "cancelled")
      end

      elapsed = Time.utc - run.started_at
      stop = run.started_at + run.duration

      if elapsed < PROVISION_SECONDS.seconds
        App::Services::ComputeStatus.new(App::Services::ComputeState::Provisioning)
      elsif elapsed < run.duration
        App::Services::ComputeStatus.new(App::Services::ComputeState::Running, run.started_at)
      else
        App::Services::ComputeStatus.new(App::Services::ComputeState::Succeeded, run.started_at, stop)
      end
    end

    def cancel(ref : String) : Bool
      if run = @@runs[ref]?
        run.cancelled = true
        true
      else
        false
      end
    end

    def logs(ref : String) : String?
      "[fake] simulated run #{ref}"
    end
  end
end
