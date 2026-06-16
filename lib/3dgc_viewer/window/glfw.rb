# frozen_string_literal: true

require "ffi"
require_relative "../errors"
require_relative "../library_locator"
require_relative "keymap"

module ThreeDgcViewer
  module Window
    class GLFW
      GLFW_CLIENT_API = 0x00022001
      GLFW_VISIBLE = 0x00020004
      GLFW_NO_API = 0
      GLFW_FALSE = 0
      GLFW_TRUE = 1
      GLFW_PRESS = 1
      GLFW_RELEASE = 0
      GLFW_REPEAT = 2
      MOUSE_BUTTON_LEFT = 0
      MOUSE_BUTTON_RIGHT = 1
      MOUSE_BUTTON_MIDDLE = 2

      module Native
        extend FFI::Library

        class << self
          attr_reader :loaded

          def load!
            return if @loaded

            location = LibraryLocator.glfw_location
            ffi_lib location.path
            attach_function :glfwInit, [], :int
            attach_function :glfwGetError, [:pointer], :int
            attach_function :glfwTerminate, [], :void
            attach_function :glfwWindowHint, [:int, :int], :void
            attach_function :glfwCreateWindow, [:int, :int, :string, :pointer, :pointer], :pointer
            attach_function :glfwDestroyWindow, [:pointer], :void
            attach_function :glfwWindowShouldClose, [:pointer], :int
            attach_function :glfwSetWindowShouldClose, [:pointer, :int], :void
            attach_function :glfwPollEvents, [], :void
            attach_function :glfwWaitEventsTimeout, [:double], :void
            attach_function :glfwGetFramebufferSize, [:pointer, :pointer, :pointer], :void
            attach_function :glfwGetWindowSize, [:pointer, :pointer, :pointer], :void
            attach_function :glfwSetWindowSize, [:pointer, :int, :int], :void
            attach_function :glfwSetFramebufferSizeCallback, [:pointer, :pointer], :pointer
            attach_function :glfwSetKeyCallback, [:pointer, :pointer], :pointer
            attach_function :glfwSetDropCallback, [:pointer, :pointer], :pointer
            attach_function :glfwSetCursorPosCallback, [:pointer, :pointer], :pointer
            attach_function :glfwSetMouseButtonCallback, [:pointer, :pointer], :pointer
            attach_function :glfwSetScrollCallback, [:pointer, :pointer], :pointer
            attach_function :glfwGetTime, [], :double
            attach_function :glfwSetWindowTitle, [:pointer, :string], :void
            @loaded = true
          rescue LoadError, FFI::NotFoundError => e
            detail = location ? " from #{LibraryLocator.describe_location(location)}" : ""
            raise WindowError, "failed to load GLFW#{detail} (set GLFW_LIB if needed): #{e.message}"
          end

          def last_error_message
            description_ptr = FFI::MemoryPointer.new(:pointer)
            code = glfwGetError(description_ptr)
            description = description_ptr.read_pointer
            text = description.null? ? nil : description.read_string
            return nil if code.zero? && text.to_s.empty?

            ["GLFW error #{code}", text].compact.join(": ")
          end
        end
      end

      attr_reader :ptr, :width, :height

      class << self
        def retain_glfw
          glfw_lifecycle_mutex.synchronize do
            if glfw_ref_count.zero? && Native.glfwInit.zero?
              raise WindowError, yield
            end
            @glfw_ref_count = glfw_ref_count + 1
          end
        end

        def release_glfw
          glfw_lifecycle_mutex.synchronize do
            @glfw_ref_count = [glfw_ref_count - 1, 0].max
            Native.glfwTerminate if @glfw_ref_count.zero?
          end
        end

        def glfw_ref_count
          @glfw_ref_count ||= 0
        end

        private

        def glfw_lifecycle_mutex
          @glfw_lifecycle_mutex ||= Mutex.new
        end
      end

      def self.platform_hint
        case LibraryLocator.platform
        when /^linux-/
          "check DISPLAY/WAYLAND_DISPLAY and installed X11/Wayland GLFW dependencies"
        when /^macos-/
          "check that the process can create GUI windows and that GLFW is installed or GLFW_LIB is set"
        when /^windows-/
          "check that glfw3.dll is discoverable or set GLFW_LIB"
        else
          "check that GLFW is installed or set GLFW_LIB"
        end
      end

      def initialize(width:, height:, title:, visible: true)
        Native.load!
        self.class.retain_glfw { glfw_failure_message("glfwInit failed") }
        @owns_glfw = true
        @width = width
        @height = height
        @callbacks = {}
        @destroyed = false

        Native.glfwWindowHint(GLFW_CLIENT_API, GLFW_NO_API)
        Native.glfwWindowHint(GLFW_VISIBLE, visible ? GLFW_TRUE : GLFW_FALSE)
        @ptr = Native.glfwCreateWindow(width, height, title, FFI::Pointer::NULL, FFI::Pointer::NULL)
        if @ptr.null?
          self.class.release_glfw
          @owns_glfw = false
          raise WindowError, glfw_failure_message("glfwCreateWindow failed")
        end

        install_callbacks
      end

      def should_close?
        Native.glfwWindowShouldClose(@ptr) != 0
      end

      def request_close
        Native.glfwSetWindowShouldClose(@ptr, 1)
      end

      def poll_events
        Native.glfwPollEvents
      end

      def wait_events_timeout(timeout)
        Native.glfwWaitEventsTimeout(timeout.to_f)
      end

      def framebuffer_size
        width_ptr = FFI::MemoryPointer.new(:int)
        height_ptr = FFI::MemoryPointer.new(:int)
        Native.glfwGetFramebufferSize(@ptr, width_ptr, height_ptr)
        [width_ptr.read_int, height_ptr.read_int]
      end

      def set_size(width, height)
        @width = width
        @height = height
        Native.glfwSetWindowSize(@ptr, width, height)
      end

      def title=(title)
        Native.glfwSetWindowTitle(@ptr, title)
      end

      def on_key(&block)
        @on_key = block
      end

      def on_drop(&block)
        @on_drop = block
      end

      def on_resize(&block)
        @on_resize = block
      end

      def on_cursor(&block)
        @on_cursor = block
      end

      def on_mouse_button(&block)
        @on_mouse_button = block
      end

      def on_scroll(&block)
        @on_scroll = block
      end

      def destroy
        return if @destroyed

        @destroyed = true
        if @ptr && !@ptr.null?
          Native.glfwDestroyWindow(@ptr)
          @ptr = nil
        end
        self.class.release_glfw if @owns_glfw
        @owns_glfw = false
      end

      private

      def glfw_failure_message(message)
        [message, Native.last_error_message, self.class.platform_hint].compact.join("; ")
      end

      def install_callbacks
        @callbacks[:key] = FFI::Function.new(:void, [:pointer, :int, :int, :int, :int]) do |_window, key, _scancode, action, _mods|
          @on_key&.call(key, action) unless @destroyed
        end
        Native.glfwSetKeyCallback(@ptr, @callbacks[:key])

        @callbacks[:drop] = FFI::Function.new(:void, [:pointer, :int, :pointer]) do |_window, count, paths_ptr|
          unless @destroyed
            paths = count.times.map { |i| paths_ptr.get_pointer(i * FFI::Pointer.size).read_string }
            @on_drop&.call(paths)
          end
        end
        Native.glfwSetDropCallback(@ptr, @callbacks[:drop])

        @callbacks[:resize] = FFI::Function.new(:void, [:pointer, :int, :int]) do |_window, width, height|
          unless @destroyed
            @width = width
            @height = height
            @on_resize&.call(width, height)
          end
        end
        Native.glfwSetFramebufferSizeCallback(@ptr, @callbacks[:resize])

        @callbacks[:cursor] = FFI::Function.new(:void, [:pointer, :double, :double]) do |_window, x, y|
          @on_cursor&.call(x, y) unless @destroyed
        end
        Native.glfwSetCursorPosCallback(@ptr, @callbacks[:cursor])

        @callbacks[:mouse_button] = FFI::Function.new(:void, [:pointer, :int, :int, :int]) do |_window, button, action, mods|
          @on_mouse_button&.call(button, action, mods) unless @destroyed
        end
        Native.glfwSetMouseButtonCallback(@ptr, @callbacks[:mouse_button])

        @callbacks[:scroll] = FFI::Function.new(:void, [:pointer, :double, :double]) do |_window, x_offset, y_offset|
          @on_scroll&.call(x_offset, y_offset) unless @destroyed
        end
        Native.glfwSetScrollCallback(@ptr, @callbacks[:scroll])
      end
    end
  end
end
