require "openssl"
require "openssl/cipher"
require "openssl/hmac"
require "crypto/subtle"
require "digest/sha256"
require "base64"
require "random/secure"
require "../constants"

module App::Services
  # Symmetric encryption for secrets at rest (CVAT credentials, registry pull
  # secrets). Uses AES-256-CBC with encrypt-then-MAC (HMAC-SHA256) for
  # authenticated encryption, relying only on widely-available OpenSSL bindings.
  #
  # Wire format (base64): iv(16) || hmac(32) || ciphertext
  module CryptoService
    # Independent 256-bit keys for encryption and authentication, derived from
    # the configured master secret.
    ENC_KEY = Digest::SHA256.digest("#{App::CREDENTIAL_ENC_KEY}:enc")
    MAC_KEY = Digest::SHA256.digest("#{App::CREDENTIAL_ENC_KEY}:mac")

    IV_SIZE  = 16
    MAC_SIZE = 32

    def self.encrypt(plaintext : String) : String
      cipher = OpenSSL::Cipher.new("aes-256-cbc")
      cipher.encrypt
      cipher.key = ENC_KEY
      iv = Random::Secure.random_bytes(IV_SIZE)
      cipher.iv = iv

      buffer = IO::Memory.new
      buffer.write(cipher.update(plaintext))
      buffer.write(cipher.final)
      ciphertext = buffer.to_slice

      mac = hmac(iv, ciphertext)

      output = IO::Memory.new
      output.write(iv)
      output.write(mac)
      output.write(ciphertext)
      Base64.strict_encode(output.to_slice)
    end

    def self.decrypt(encoded : String) : String
      raw = Base64.decode(encoded)
      raise "ciphertext too short" if raw.size < IV_SIZE + MAC_SIZE

      iv = raw[0, IV_SIZE]
      mac = raw[IV_SIZE, MAC_SIZE]
      ciphertext = raw[(IV_SIZE + MAC_SIZE)..]

      expected = hmac(iv, ciphertext)
      raise "credential authentication failed" unless Crypto::Subtle.constant_time_compare(mac, expected)

      cipher = OpenSSL::Cipher.new("aes-256-cbc")
      cipher.decrypt
      cipher.key = ENC_KEY
      cipher.iv = iv

      buffer = IO::Memory.new
      buffer.write(cipher.update(ciphertext))
      buffer.write(cipher.final)
      String.new(buffer.to_slice)
    end

    private def self.hmac(iv : Bytes, ciphertext : Bytes) : Bytes
      data = IO::Memory.new
      data.write(iv)
      data.write(ciphertext)
      OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA256, MAC_KEY, data.to_slice)
    end
  end
end
