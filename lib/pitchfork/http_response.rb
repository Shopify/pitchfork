# -*- encoding: binary -*-
# frozen_string_literal: true
# :enddoc:

module Pitchfork
  # Writes a Rack response to your client using the HTTP/1.1 specification.
  # You use it by simply doing:
  #
  #   status, headers, body = rack_app.call(env)
  #   http_response_write(socket, status, headers, body)
  #
  # Most header correctness (including Content-Length and Content-Type)
  # is the job of Rack, with the exception of the "Date" and "Status" header.
  module HttpResponse
    STATUS_CODES = defined?(Rack::Utils::HTTP_STATUS_CODES) ?
                   Rack::Utils::HTTP_STATUS_CODES : {}

    ILLEGAL_HEADER_VALUE = /[\x00-\x08\x0A-\x1F\x7F]/
    VALID_HEADER_KEY = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

    # internal API, code will always be common-enough-for-even-old-Rack
    def err_response(code, response_start_sent)
      "#{response_start_sent ? '' : 'HTTP/1.1 '}" \
        "#{code} #{STATUS_CODES[code]}\r\n\r\n"
    end

    def append_header(buf, key, value)
      key = header_bytes(key)
      return unless VALID_HEADER_KEY.match?(key)

      case value
      when Array # Rack 3
        value.each do |v|
          v = header_bytes(v)
          next if ILLEGAL_HEADER_VALUE.match?(v)
          buf << key << ": " << v << "\r\n"
        end
      else
        value = header_bytes(value)
        if value.include?("\n") # Rack 2
          # avoiding blank, key-only cookies with /\n+/
          value.split(/\n+/).each do |v|
            next if ILLEGAL_HEADER_VALUE.match?(v)
            buf << key << ": " << v << "\r\n"
          end
        else
          return if ILLEGAL_HEADER_VALUE.match?(value)
          buf << key << ": " << value << "\r\n"
        end
      end
    end

    # Check and write bytes, not characters: obs-text (0x80-0xFF) is valid in
    # field values even when the String's encoding says it is invalid, and
    # the response buffer is binary. ASCII-only and binary Strings are used
    # as they are to avoid a copy.
    private def header_bytes(str)
      str = str.to_s
      str.ascii_only? || str.encoding == Encoding::BINARY ? str : str.b
    end

    private def sanitize_status(status, code)
      status = header_bytes(status)
      ILLEGAL_HEADER_VALUE.match?(status) ? code.to_s : status
    end

    # writes the rack_response to socket as an HTTP response
    def http_response_write(socket, status, headers, body,
                            req = Pitchfork::HttpParser.new)
      hijack = nil

      if headers
        code = status.to_i
        msg = STATUS_CODES[code]
        start = req.response_start_sent ? '' : 'HTTP/1.1 '
        buf = "#{start}#{msg ? %Q(#{code} #{msg}) : sanitize_status(status, code)}\r\n" \
              "Date: #{httpdate}\r\n" \
              "Connection: close\r\n".b
        headers.each do |key, value|
          next if (key.bytesize == 4 && key.casecmp?("date")) ||
                  (key.bytesize == 10 && key.casecmp?("connection"))

          if key == "rack.hijack"
            # This should only be hit under Rack >= 1.5, as this was an illegal
            # key in Rack < 1.5
            hijack = value
          else
            append_header(buf, key, value)
          end
        end

        # If the body is an array, we can directly send it with the headers in a single
        # IO#write call.
        # The vast majority of responses should qualify.
        if !hijack && body.is_a?(Array) && body.size < 1000
          socket.write(buf, "\r\n", *body)
          return
        end

        socket.write(buf << "\r\n")
      end

      if hijack
        req.hijacked!
        hijack.call(socket)
      elsif body.respond_to?(:each)
        body.each { |chunk| socket.write(chunk) }
      else
        body.call(socket)
      end
    end
  end
end
