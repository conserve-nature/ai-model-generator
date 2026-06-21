# Unit spec for the GenerationJob state machine predicates — no database required
# (instances are built in memory; no query is issued).
ENV["PG_DATABASE_URL"] ||= "postgres://localhost/unused_by_this_spec"
ENV["JWT_SECRET"] ||= "test-secret"

require "spec"
# Load the full application (models, services, config). config.cr only *parses*
# PG_DATABASE_URL — it does not open a connection — so in-memory model instances
# and predicate checks work without a live database.
require "../../src/config"

alias GenerationJob = App::Models::GenerationJob
alias JobState = App::Models::GenerationJob::State

private def job_in(state : JobState) : GenerationJob
  job = GenerationJob.new
  job.state = state
  job
end

describe App::Models::GenerationJob do
  describe "#active?" do
    it "is true for the in-flight states" do
      [JobState::Queued, JobState::Provisioning, JobState::Running, JobState::Uploading].each do |state|
        job_in(state).active?.should be_true
      end
    end

    it "is false before launch and after completion" do
      [JobState::Draft, JobState::Estimating, JobState::AwaitingPayment,
       JobState::Succeeded, JobState::Failed, JobState::Cancelled].each do |state|
        job_in(state).active?.should be_false
      end
    end

    it "matches the ACTIVE_STATES constant exactly" do
      GenerationJob::ACTIVE_STATES.should eq(
        [JobState::Queued, JobState::Provisioning, JobState::Running, JobState::Uploading])
    end
  end

  describe "#terminal?" do
    it "is true only for Succeeded, Failed and Cancelled" do
      [JobState::Succeeded, JobState::Failed, JobState::Cancelled].each do |state|
        job_in(state).terminal?.should be_true
      end
    end

    it "is false for every non-terminal state" do
      [JobState::Draft, JobState::Estimating, JobState::AwaitingPayment,
       JobState::Queued, JobState::Provisioning, JobState::Running, JobState::Uploading].each do |state|
        job_in(state).terminal?.should be_false
      end
    end
  end

  it "covers every enum value as exactly one of active / terminal / pre-flight" do
    JobState.each do |state|
      job = job_in(state)
      # No state is both active and terminal.
      (job.active? && job.terminal?).should be_false
    end
  end
end
