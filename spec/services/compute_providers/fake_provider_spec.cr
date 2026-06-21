# Unit spec for the fake compute provider — pure, no database required.
ENV["PG_DATABASE_URL"] ||= "postgres://localhost/unused_by_this_spec"
ENV["JWT_SECRET"] ||= "test-secret"

require "spec"
require "../../../src/services/compute_providers/fake_provider"

alias FakeCompute = App::Services::ComputeProviders::FakeProvider

private def job_spec(job_id : UUID, storage_gb : Int32 = 10) : App::Services::JobSpec
  App::Services::JobSpec.new(
    job_id: job_id,
    org_id: UUID.random,
    image_ref: "example/image:latest",
    instance_type: "g4dn.xlarge",
    storage_gb: storage_gb,
    env: {} of String => String,
  )
end

describe App::Services::ComputeProviders::FakeProvider do
  it "reports its provider key" do
    FakeCompute.new.provider_key.should eq("fake")
  end

  it "launches a job and returns a stable provider ref" do
    provider = FakeCompute.new
    id = UUID.random
    provider.launch(job_spec(id)).should eq("fake-#{id}")
  end

  it "is Provisioning immediately after launch" do
    provider = FakeCompute.new
    ref = provider.launch(job_spec(UUID.random))
    status = provider.poll(ref)
    status.state.provisioning?.should be_true
  end

  it "reports Failed for an unknown ref" do
    status = FakeCompute.new.poll("fake-does-not-exist")
    status.state.failed?.should be_true
    status.error.should eq("unknown ref")
  end

  it "transitions a cancelled run to Failed" do
    provider = FakeCompute.new
    ref = provider.launch(job_spec(UUID.random))
    provider.cancel(ref).should be_true

    status = provider.poll(ref)
    status.state.failed?.should be_true
    status.error.should eq("cancelled")
  end

  it "returns false when cancelling an unknown ref" do
    FakeCompute.new.cancel("fake-nope").should be_false
  end

  it "exposes simulated logs for a ref" do
    FakeCompute.new.logs("fake-xyz").should eq("[fake] simulated run fake-xyz")
  end
end
