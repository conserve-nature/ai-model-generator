require "../services/job_service"

module App::Jobs
  # Polls active generation jobs against the compute provider: launches queued
  # jobs, advances state, registers artifacts, and bills completed runtime.
  class JobReconciler
    def self.run
      App::Services::JobService.reconcile_all
    end
  end
end
