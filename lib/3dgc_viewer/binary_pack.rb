# frozen_string_literal: true

module ThreeDgcViewer
  module BinaryPack
    PACKED_VALUE_BYTES = {
      "e*" => 4,
      "L<*" => 4,
      "l<*" => 4
    }.freeze

    module_function

    def f32(*values)
      pack_values(values, "e*")
    end

    def u32(*values)
      pack_values(values, "L<*")
    end

    def i32(*values)
      pack_values(values, "l<*")
    end

    def concat(*chunks)
      buffer = String.new(capacity: chunks.sum(&:bytesize), encoding: Encoding::BINARY)
      chunks.each { |chunk| buffer << chunk }
      buffer
    end

    def pack_values(values, directive)
      if values.none? { |value| value.is_a?(Array) }
        return values.pack(directive).b
      end

      if values.length == 1 && values.first.is_a?(Array)
        array = values.first
        return array.pack(directive).b if array.none? { |value| value.is_a?(Array) }
      end

      buffer = String.new(
        capacity: packed_value_count(values) * PACKED_VALUE_BYTES.fetch(directive),
        encoding: Encoding::BINARY
      )
      append_packed_values(buffer, values, directive)
      buffer
    end

    def append_packed_values(buffer, values, directive)
      if values.is_a?(Array)
        if values.none? { |value| value.is_a?(Array) }
          buffer << values.pack(directive)
        else
          values.each { |value| append_packed_values(buffer, value, directive) }
        end
      else
        buffer << [values].pack(directive)
      end
    end

    def packed_value_count(values)
      return 1 unless values.is_a?(Array)

      values.sum { |value| packed_value_count(value) }
    end
  end
end
