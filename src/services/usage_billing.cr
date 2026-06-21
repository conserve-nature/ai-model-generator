require "./billing_service"
require "../models/generation_job"
require "../models/usage_charge"
require "../models/instance_pricing"

module App::Services
  # Per-job, usage-based billing built on the template's PaymentProvider seam.
  # Flow: authorize a hold for the estimate at confirm time, then capture the
  # actual amount (from measured runtime) on success, or release on infra failure.
  #
  # Note: usage charges are tracked standalone in `usage_charges` (the template's
  # `invoices` require a subscription). A future enhancement can roll open usage
  # charges into a subscription invoice via the invoice generator.
  module UsageBilling
    Log = ::Log.for(self)

    # Fallback hourly rate (cents, incl. margin) when no pricing row matches.
    FALLBACK_RATE_CENTS_PER_HOUR = (ENV["FALLBACK_RATE_CENTS_PER_HOUR"]? || 300).to_i64

    private def self.provider : PaymentProvider
      BillingService.payment_provider
    end

    # Hourly rate including margin (cents) for an instance type.
    def self.hourly_rate_cents(instance_type : String) : Int64
      if pricing = App::Models::InstancePricing.lookup(instance_type)
        (pricing.price_cents_per_hour.to_f * pricing.margin_multiplier).ceil.to_i64
      else
        FALLBACK_RATE_CENTS_PER_HOUR
      end
    end

    def self.amount_for(instance_type : String, runtime_seconds : Int32) : Int64
      rate = hourly_rate_cents(instance_type)
      (rate.to_f * runtime_seconds / 3600.0).ceil.to_i64
    end

    # Place the authorization hold for the job's estimate. Returns the reference.
    def self.authorize(job : App::Models::GenerationJob) : String
      org = job.organization.not_nil!
      provider.authorize(org, job.estimated_cost_cents || 0_i64, job.id.to_s)
    end

    # Capture actuals and record a usage charge. Idempotent on generation_job_id.
    def self.finalize(job : App::Models::GenerationJob, runtime_seconds : Int32) : App::Models::UsageCharge
      if existing = App::Models::UsageCharge.find_by?(generation_job_id: job.id)
        return existing
      end

      rate = hourly_rate_cents(job.instance_type)
      amount = (rate.to_f * runtime_seconds / 3600.0).ceil.to_i64

      capture_ref = nil
      if ref = job.payment_intent_ref
        capture_ref = provider.capture(ref, amount)
      end

      charge = App::Models::UsageCharge.new(
        organization_id: job.organization_id,
        generation_job_id: job.id,
        runtime_seconds: runtime_seconds,
        unit_rate_cents: rate,
        amount_cents: amount,
        stripe_usage_record_id: capture_ref
      )
      charge.save!
      Log.info { "Billed job=#{job.id} runtime=#{runtime_seconds}s amount=#{amount}c" }
      charge
    end

    # Release the hold without charging (infra failure / cancellation pre-run).
    def self.release(job : App::Models::GenerationJob) : Bool
      if ref = job.payment_intent_ref
        provider.release(ref)
      else
        true
      end
    end
  end
end
