module App::Services
  abstract class PaymentProvider
    # Provider identifier (e.g. "stripe", "manual")
    abstract def provider_key : String

    # Create a customer record on the provider side.
    # Returns the provider's customer ID for future charges.
    abstract def create_customer(org : App::Models::Organization, email : String) : String

    # Charge a payment method for the given invoice.
    # `token` is provider-specific (e.g. card token, payment method ID).
    # Returns the provider's charge/payment reference ID.
    abstract def charge(invoice : App::Models::Invoice, amount : Int64, token : String?) : String

    # Refund a previously captured payment.
    # Returns true if the refund was accepted by the provider.
    abstract def refund(payment : App::Models::Payment) : Bool

    # -------------------------------------------------------------------------
    # Usage-based (authorize-then-capture) flow for per-job billing.
    # Defaults are no-ops so providers without holds (e.g. manual) still work;
    # the Stripe provider overrides these with real PaymentIntents.
    # -------------------------------------------------------------------------

    # Place a hold for up to `amount_cents`. Returns a hold/PaymentIntent reference.
    def authorize(org : App::Models::Organization, amount_cents : Int64, idempotency_key : String) : String
      "AUTH-#{idempotency_key}"
    end

    # Capture `amount_cents` (<= the authorized amount) against a prior hold.
    # Returns a charge/payment reference for idempotent payment recording.
    def capture(reference : String, amount_cents : Int64) : String
      reference
    end

    # Release/void an uncaptured hold (e.g. on infra failure).
    def release(reference : String) : Bool
      true
    end
  end
end
