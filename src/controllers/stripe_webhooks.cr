require "openssl/hmac"
require "crypto/subtle"
require "json"

# Stripe webhook receiver. Verifies the signature and records confirmatory
# events. Usage charges are captured synchronously at job completion, so these
# events are mainly for reconciliation/auditing and refunds.
class App::StripeWebhooks < App::Base
  base "/webhooks/stripe"

  # Skip the default JSON responder body parsing — we need the raw payload.
  @[AC::Route::POST("/")]
  def receive
    payload = request.body.try(&.gets_to_end) || ""
    signature = request.headers["Stripe-Signature"]?

    unless verify(payload, signature)
      Log.warn { "Rejected Stripe webhook with invalid signature" }
      raise Error::Unauthorized.new("Invalid signature")
    end

    event = JSON.parse(payload)
    type = event["type"]?.try(&.as_s) || "unknown"
    Log.info { "Stripe webhook received: #{type}" }

    # Handlers are intentionally light — capture/charge are done inline elsewhere.
    case type
    when "payment_intent.succeeded", "payment_intent.payment_failed", "charge.refunded"
      # No-op for MVP beyond logging; hook point for future reconciliation.
    else
      # ignore other event types
    end

    {received: true}
  end

  private def verify(payload : String, signature : String?) : Bool
    secret = App::STRIPE_WEBHOOK_SECRET
    # If no secret configured (dev), accept; in production this should be set.
    return true if secret.empty?
    return false unless signature

    timestamp = nil
    provided = nil
    signature.split(',').each do |part|
      kv = part.split('=', 2)
      next unless kv.size == 2
      case kv[0]
      when "t"  then timestamp = kv[1]
      when "v1" then provided = kv[1]
      end
    end
    return false unless timestamp && provided

    signed_payload = "#{timestamp}.#{payload}"
    expected = OpenSSL::HMAC.hexdigest(OpenSSL::Algorithm::SHA256, secret, signed_payload)
    Crypto::Subtle.constant_time_compare(expected, provided)
  end
end
