# frozen_string_literal: true

require "logger"
require_relative "binary_pack"
require_relative "byte_size"
require_relative "camera"
require_relative "frame_statistics"
require_relative "gaussian"
require_relative "gaussian_resources"
require_relative "library_locator"
require_relative "passes"
require_relative "ply_loader"
require_relative "recent_files"
require_relative "scene_uniform"
require_relative "shader_loader"
require_relative "screenshot_writer"
require_relative "wgpu/surface_shim"
require_relative "window/glfw"

module ThreeDgcViewer
  class AppState
    GPU_MEMORY_WARNING_BYTES = 4 * 1024 * 1024 * 1024
    DEFAULT_TURNTABLE_SPEED = 15.0
    PASS_IVARS = %i[
      @preprocess_pass @prefix_scan_pass @duplicate_pass @radix_sort_pass
      @tile_range_pass @tile_render_pass @screen_blit_pass @axis_pass
    ].freeze

    attr_reader :window, :scene_type, :resources, :camera, :scene_uniform, :show_axis, :recent_files,
                :render_width, :render_height, :time_speed, :time_range, :time_paused,
                :turntable_speed, :turntable_enabled

    def initialize(window, logger: Logger.new($stderr), show_axis: true,
                   render_width: Scene::SCREEN_WIDTH, render_height: Scene::SCREEN_HEIGHT,
                   follow_window_render_size: false, initial_camera: nil,
                   initial_time: 0.0, time_speed: Scene::TIME_SPEED, time_range: nil, time_paused: false,
                   turntable_speed: 0.0,
                   power_preference: :high_performance, present_mode: nil,
                   background_color: [0.0, 0.0, 0.0, 1.0], exposure: 1.0, gamma: 1.0,
                   brightness: 0.0, contrast: 1.0, opacity_threshold: 0.0, scale_multiplier: 1.0,
                   sh_degree: PlyLoader::MAX_SH_DEGREE,
                   max_gaussians: PlyLoader::MAX_VERTEX_COUNT,
                   max_file_bytes: nil,
                   max_gpu_buffer_bytes: nil,
                   shader_dev: false, watch_files: false, pair_capacity_factor: 32, recent_files_store: nil)
      @window = window
      @logger = logger
      @show_axis = show_axis
      @follow_window_render_size = follow_window_render_size
      @time_speed = time_speed.to_f
      @time_range = time_range
      @time_paused = time_paused
      @turntable_speed = turntable_speed.to_f
      @turntable_enabled = !@turntable_speed.zero?
      @power_preference = power_preference
      @requested_present_mode = present_mode
      @watch_files = watch_files
      @pair_capacity_factor = pair_capacity_factor
      @recent_files_store = recent_files_store
      @sh_degree = PlyLoader.validate_sh_degree(sh_degree)
      @max_gaussians = PlyLoader.validate_max_vertex_count(max_gaussians)
      @max_file_bytes = PlyLoader.validate_max_file_bytes(max_file_bytes)
      @max_gpu_buffer_bytes = validate_optional_positive_int(max_gpu_buffer_bytes, "max GPU buffer bytes")
      @shader_dev = shader_dev
      @render_width = positive_int(render_width)
      @render_height = positive_int(render_height)
      sync_render_size_to_window if @follow_window_render_size
      @is_surface_configured = false
      @scene_dirty = true
      @scene_type = :gaussian3d
      @scene_bounds = Gaussian::Bounds.empty
      @scene_label = nil
      @scene_path = nil
      @scene_mtime = nil
      @recent_files = @recent_files_store&.load || []
      @last_fps = nil
      @resource_generation = 0
      @released = false
      @pair_overflow_readback = nil
      @frame_statistics = FrameStatistics.new
      @last_update_time = monotonic_time
      @fps_timer = monotonic_time
      @frame_count = 0
      @default_camera = copy_camera(initial_camera || Camera.default(width: window.width, height: window.height))
      @camera = copy_camera(@default_camera)
      @camera_controller = CameraController.new
      @camera_controller.sync_from_camera(@camera)
      @scene_uniform = SceneUniform.new(
        screen_width: @render_width,
        screen_height: @render_height,
        background_color: background_color,
        exposure: exposure,
        gamma: gamma,
        brightness: brightness,
        contrast: contrast,
        opacity_threshold: opacity_threshold,
        scale_multiplier: scale_multiplier
      )
      @scene_uniform.update_camera(@camera)
      @scene_uniform.set_time(initial_time, range: @time_range)
      @resources = build_gaussian_resources(Gaussian::GaussianSet.new(kind: :gaussian3d, items: []))
    end

    def initialize_gpu
      require "wgpu"

      WGPU::SurfaceShim.load!
      @logger.info("wgpu-native: #{::WGPU::Native.library_path}")
      surface_shim = LibraryLocator.surface_shim_location
      @logger.info("surface shim: #{surface_shim.path} (#{surface_shim.source}, exists=#{surface_shim.exists})")

      @instance = ::WGPU::Instance.new
      surface_ptr = WGPU::SurfaceShim.rbwgv_create_surface(@instance.handle, @window.ptr)
      raise WgpuError, null_surface_message if surface_ptr.null?

      @surface = ::WGPU::Surface.new(surface_ptr, @instance)
      @adapter = request_adapter!
      @device = request_device!
      @queue = @device.queue
      @logger.info("Adapter: #{@adapter.info.inspect}") if @adapter.respond_to?(:info)
      configure_surface
      sync_render_size_to_window if @follow_window_render_size
      create_render_targets
      create_gpu_scene
      create_passes
      @is_surface_configured = true
    rescue ::WGPU::Error => e
      raise WgpuError, e.message
    end

    def handle_key(key, action)
      pressed = action == Window::GLFW::GLFW_PRESS || action == Window::GLFW::GLFW_REPEAT
      return @window.request_close if key == Window::Keymap::KEY_ESCAPE && pressed
      return if pressed && handle_shortcut(key)

      @scene_dirty = true if @camera_controller.handle_key(key, pressed)
    end

    def handle_mouse_button(button, action, x, y)
      pressed = action == Window::GLFW::GLFW_PRESS
      if pressed
        mode = pointer_mode_for(button)
        @scene_dirty = true if mode && @camera_controller.begin_pointer(mode, x, y)
        return
      end

      @scene_dirty = true if action == Window::GLFW::GLFW_RELEASE && @camera_controller.end_pointer
    end

    def handle_cursor(x, y)
      @scene_dirty = true if @camera_controller.move_pointer(@camera, x, y) == :active
    end

    def handle_scroll(_x_offset, y_offset)
      @scene_dirty = true if @camera_controller.scroll(@camera, y_offset) == :active
    end

    def handle_drops(paths, max_pairs: nil)
      paths = Array(paths).compact
      return @logger.warn("drop ignored: no files") if paths.empty?

      if paths.length == 1
        handle_drop(paths.first, max_pairs: max_pairs)
      else
        handle_multiple_drops(paths, max_pairs: max_pairs)
      end
    end

    def handle_multiple_drops(paths, max_pairs: nil)
      @logger.warn("multiple files dropped; loading first valid file and ignoring the rest")
      paths.each do |path|
        return true if handle_drop(path, max_pairs: max_pairs)
      end
      false
    end

    def handle_drop(path, max_pairs: nil)
      path = validate_scene_file!(path)
      gaussian_set = PlyLoader.parse_file(
        path,
        retain_items: false,
        sh_degree: @sh_degree,
        max_vertex_count: @max_gaussians,
        max_file_bytes: @max_file_bytes
      )
      replace_gaussians(gaussian_set, max_pairs: max_pairs)
      @scene_path = path
      @scene_mtime = safe_mtime(path)
      @scene_label = File.basename(path)
      add_recent_file(path)
      @logger.info("loaded #{gaussian_set.kind} with #{gaussian_set.count} gaussians")
      log_resource_estimate
      update_window_title
      if gaussian_set.statistics.invalid_count.positive?
        @logger.warn("ignored #{gaussian_set.statistics.invalid_count} invalid gaussians")
      end
      true
    rescue ResourceError => e
      @logger.error("scene load failed for #{path}: #{e.message}")
      false
    rescue PlyError, SystemCallError => e
      @logger.error("PLY load failed for #{path}: #{e.message}")
      false
    end

    def resize(width, height)
      @camera.aspect = width.to_f / height.to_f if height.positive?
      if @is_surface_configured
        configure_surface
        recreate_depth_target
        resize_render_target(width, height) if @follow_window_render_size
      end
      @scene_dirty = true
    end

    def update
      now = monotonic_time
      dt = now - @last_update_time
      @last_update_time = now

      reload_changed_scene if @watch_files
      @scene_dirty = true if @camera_controller.update_camera(@camera, dt) == :active
      @scene_dirty = true if update_turntable(dt) == :active
      @scene_uniform.update_camera(@camera)
      @scene_uniform.update_gaussian_count(@resources.gaussian_count)
      @scene_uniform.update_time(dt, speed: @time_speed, range: @time_range) if Scene.dynamic?(@scene_type) && !@time_paused
      @queue&.write_buffer(@scene_uniform_buffer, 0, @scene_uniform.pack) if @scene_uniform_buffer
    end

    def render
      frame_started = monotonic_time
      if @is_surface_configured && framebuffer_visible?
        render_gpu_frame
        @frame_statistics.record(monotonic_time - frame_started)
      end
      @frame_count += 1
      now = monotonic_time
      return if now - @fps_timer < 5.0

      @last_fps = (@frame_count / (now - @fps_timer)).round(1)
      @logger.info(fps_log_message(@frame_statistics.snapshot))
      @frame_statistics.reset
      update_window_title
      @frame_count = 0
      @fps_timer = now
    end

    def render_texture_rgb_nonzero?
      bytes = checked_render_texture_rgba_bytes
      bytes.bytes.each_slice(4).any? do |red, green, blue, _alpha|
        red.to_i.positive? || green.to_i.positive? || blue.to_i.positive?
      end
    end

    def render_texture_statistics
      bytes = checked_render_texture_rgba_bytes
      stats = {
        width: @render_width,
        height: @render_height,
        pixels: @render_width * @render_height,
        nonzero_rgb_pixels: 0,
        rgb_sum: 0,
        alpha_sum: 0,
        luminance_histogram: Array.new(16, 0),
        checksum: fnv1a32(bytes)
      }
      bytes.bytes.each_slice(4) do |red, green, blue, alpha|
        red = red.to_i
        green = green.to_i
        blue = blue.to_i
        stats[:nonzero_rgb_pixels] += 1 if red.positive? || green.positive? || blue.positive?
        stats[:rgb_sum] += red + green + blue
        stats[:alpha_sum] += alpha.to_i
        bucket = [[((red + green + blue) / 3) / 16, 0].max, 15].min
        stats[:luminance_histogram][bucket] += 1
      end
      stats
    end

    def checked_render_texture_rgba_bytes
      bytes = render_texture_rgba_bytes
      expected_size = @render_width * @render_height * 4
      return bytes if bytes.bytesize == expected_size

      raise WgpuError, "render texture readback size must be #{expected_size} bytes, got #{bytes.bytesize}"
    end

    def render_texture_rgba_bytes
      data, row_bytes, bytes_per_row = read_render_texture_rows
      return data.byteslice(0, row_bytes * @render_height).to_s.b if row_bytes == bytes_per_row

      rgba = String.new(capacity: row_bytes * @render_height, encoding: Encoding::BINARY)
      @render_height.times do |row|
        rgba << data.byteslice(row * bytes_per_row, row_bytes).to_s.b
      end
      rgba
    end

    def save_screenshot(path)
      ScreenshotWriter.write(
        path: path,
        width: @render_width,
        height: @render_height,
        rgba_bytes: render_texture_rgba_bytes
      )
    end

    def set_time(value)
      @scene_uniform.set_time(value, range: @time_range)
      @queue&.write_buffer(@scene_uniform_buffer, 0, @scene_uniform.pack) if @scene_uniform_buffer
      @scene_dirty = true
    end

    def should_request_redraw?
      @scene_dirty || Scene.dynamic?(@scene_type)
    end

    def release
      return if @released

      @released = true
      release_pair_overflow_readback(@pair_overflow_readback)
      @pair_overflow_readback = nil
      release_passes
      @shader_loader&.release
      [
        @scene_uniform_buffer, @render_texture_view, @render_texture_sampler,
        @render_texture, @depth_texture_view, @depth_texture, @surface,
        @queue, @device, @adapter, @instance
      ].compact.each { |object| object.release if object.respond_to?(:release) }
      @resources&.release
      @is_surface_configured = false
    end

    def replace_gaussians(gaussian_set, max_pairs: nil, auto_fit: true)
      validate_gpu_buffer_budget!(gaussian_set, max_pairs: max_pairs)
      @resources.release
      @resources = build_gaussian_resources(gaussian_set, max_pairs: max_pairs)
      @resource_generation += 1
      new_scene_type = gaussian_set.kind
      if @preprocess_pass
        if @scene_type == new_scene_type
          @preprocess_pass.recreate_bind_group(resources: @resources, scene_uniform_buffer: @scene_uniform_buffer)
        else
          @preprocess_pass.release
          @preprocess_pass = Passes::PreprocessPass.new(
            device: @device,
            resources: @resources,
            scene_uniform_buffer: @scene_uniform_buffer,
            scene_type: new_scene_type,
            shader_loader: @shader_loader
          )
        end

        @prefix_scan_pass.recreate_bind_group(resources: @resources)
        @duplicate_pass.recreate_bind_group(resources: @resources)
        @radix_sort_pass.recreate_bind_group(resources: @resources)
        @tile_range_pass.recreate_bind_group(resources: @resources)
        @tile_render_pass.recreate_bind_group(resources: @resources, scene_uniform_buffer: @scene_uniform_buffer, render_texture_view: @render_texture_view)
        @screen_blit_pass.recreate_bind_group(resources: @resources, render_texture_view: @render_texture_view, render_texture_sampler: @render_texture_sampler)
        @axis_pass.recreate_bind_group(resources: @resources, scene_uniform_buffer: @scene_uniform_buffer, axis_length: axis_length_for_bounds(gaussian_set.statistics.bounds))
      end

      @scene_type = new_scene_type
      @scene_bounds = gaussian_set.statistics.bounds
      fit_camera_to_scene(gaussian_set.statistics.bounds) if auto_fit
      @scene_uniform.update_gaussian_count(@resources.gaussian_count)
      @scene_uniform.update_screen_size(@render_width, @render_height)
      @queue&.write_buffer(@scene_uniform_buffer, 0, @scene_uniform.pack) if @scene_uniform_buffer
      @scene_dirty = true
    end

    private

    def build_gaussian_resources(gaussian_set, max_pairs: nil)
      GaussianResources.new(
        device: @device,
        queue: @queue,
        gaussian_set: gaussian_set,
        render_width: @render_width,
        render_height: @render_height,
        max_pairs: max_pairs,
        pair_capacity_factor: @pair_capacity_factor
      )
    end

    def estimate_gaussian_resources(gaussian_set, max_pairs: nil)
      GaussianResources.new(
        gaussian_set: gaussian_set,
        render_width: @render_width,
        render_height: @render_height,
        max_pairs: max_pairs,
        pair_capacity_factor: @pair_capacity_factor
      )
    end

    def validate_gpu_buffer_budget!(gaussian_set, max_pairs: nil)
      return unless @max_gpu_buffer_bytes

      estimate = estimate_gaussian_resources(gaussian_set, max_pairs: max_pairs).estimated_buffer_bytes
      return if estimate <= @max_gpu_buffer_bytes

      raise ResourceError,
        "estimated GPU buffer usage #{ByteSize.format(estimate)} exceeds limit " \
        "#{ByteSize.format(@max_gpu_buffer_bytes)}"
    end

    def validate_scene_file!(path)
      path = path.to_s
      raise PlyError, "file path is empty" if path.empty?
      raise PlyError, "file does not exist: #{path}" unless File.exist?(path)
      raise PlyError, "not a regular file: #{path}" unless File.file?(path)
      raise PlyError, "file is not readable: #{path}" unless File.readable?(path)

      path
    end

    def validate_optional_positive_int(value, name)
      return nil if value.nil?

      integer = Integer(value, exception: false)
      raise ArgumentError, "#{name} must be positive" unless integer&.positive?

      integer
    end

    def null_surface_message
      surface_shim = LibraryLocator.surface_shim_location
      wgpu_native = LibraryLocator.wgpu_native_location
      window_ptr = @window.ptr.respond_to?(:address) ? "0x#{@window.ptr.address.to_s(16)}" : @window.ptr.inspect
      "surface shim returned null surface " \
        "(platform=#{LibraryLocator.platform}, window_ptr=#{window_ptr}, " \
        "surface_shim=#{surface_shim.path} source=#{surface_shim.source} exists=#{surface_shim.exists}, " \
        "wgpu_native=#{wgpu_native.path} source=#{wgpu_native.source} exists=#{wgpu_native.exists}" \
        "#{linux_surface_environment})"
    end

    def linux_surface_environment
      return "" unless LibraryLocator.platform.start_with?("linux-")

      values = %w[DISPLAY WAYLAND_DISPLAY XDG_SESSION_TYPE].map do |key|
        value = ENV[key]
        "#{key}=#{value && !value.empty? ? value : "<unset>"}"
      end
      ", #{values.join(", ")}"
    end

    def pointer_mode_for(button)
      case button
      when Window::GLFW::MOUSE_BUTTON_LEFT
        CameraController::POINTER_ORBIT
      when Window::GLFW::MOUSE_BUTTON_RIGHT, Window::GLFW::MOUSE_BUTTON_MIDDLE
        CameraController::POINTER_PAN
      end
    end

    def handle_shortcut(key)
      case key
      when Window::Keymap::KEY_F
        fit_camera_to_scene(@scene_bounds)
      when Window::Keymap::KEY_H
        return reload_shaders
      when Window::Keymap::KEY_L
        return reload_scene
      when Window::Keymap::KEY_R
        reset_camera
      when Window::Keymap::KEY_SPACE
        @time_paused = !@time_paused
      when Window::Keymap::KEY_T
        toggle_turntable
      when Window::Keymap::KEY_X
        @show_axis = !@show_axis
      else
        return false
      end

      @scene_dirty = true
      true
    end

    def reload_scene
      return false unless @scene_path

      handle_drop(@scene_path, max_pairs: @resources.max_pairs) == true
    end

    def reload_shaders
      return false unless @shader_dev && @device

      shader_loader = nil
      shader_loader = ShaderLoader.new(@device, cache_sources: false)
      passes = build_passes(shader_loader)
      release_passes
      @shader_loader&.release
      @shader_loader = shader_loader
      shader_loader = nil
      assign_passes(passes)
      @scene_dirty = true
      @logger.info("shaders reloaded")
      true
    rescue StandardError => e
      shader_loader&.release
      @logger.error("shader reload failed: #{e.message}")
      false
    end

    def reset_camera
      @camera = copy_camera(@default_camera)
      @camera_controller = CameraController.new
      @camera_controller.sync_from_camera(@camera)
      @scene_uniform.update_camera(@camera)
    end

    def toggle_turntable
      if @turntable_speed.zero?
        @turntable_speed = DEFAULT_TURNTABLE_SPEED
        @turntable_enabled = true
        return
      end

      @turntable_enabled = !@turntable_enabled
    end

    def update_turntable(dt)
      return :idle unless @turntable_enabled && !@turntable_speed.zero?

      radians = @turntable_speed * Math::PI / 180.0 * dt.to_f
      @camera_controller.turntable(@camera, radians)
    end

    def copy_camera(camera)
      Camera.new(
        eye: camera.eye.dup,
        target: camera.target.dup,
        up: camera.up.dup,
        aspect: camera.aspect,
        fovy: camera.fovy,
        znear: camera.znear,
        zfar: camera.zfar
      )
    end

    def resize_render_target(width, height)
      width = positive_int(width)
      height = positive_int(height)
      return if @render_width == width && @render_height == height

      @render_width = width
      @render_height = height
      @scene_uniform.update_screen_size(@render_width, @render_height)
      @queue&.write_buffer(@scene_uniform_buffer, 0, @scene_uniform.pack) if @scene_uniform_buffer
      return unless @device

      same_tile_grid = @resources.same_tile_grid?(width, height)
      recreate_render_texture
      if same_tile_grid
        @resources.resize_render_size!(width, height)
        recreate_render_texture_bindings
        @scene_dirty = true
      else
        replace_gaussians(@resources.gaussian_set, max_pairs: @resources.max_pairs, auto_fit: false)
      end
      @logger.info("render size: #{@render_width}x#{@render_height}")
    end

    def recreate_render_texture_bindings
      @tile_render_pass&.recreate_bind_group(
        resources: @resources,
        scene_uniform_buffer: @scene_uniform_buffer,
        render_texture_view: @render_texture_view
      )
      @screen_blit_pass&.recreate_bind_group(
        resources: @resources,
        render_texture_view: @render_texture_view,
        render_texture_sampler: @render_texture_sampler
      )
    end

    def fit_camera_to_scene(bounds)
      return if bounds.nil? || bounds.empty?

      @camera.fit_bounds(bounds)
      @camera_controller.fit_scene_radius(bounds.radius)
      @camera_controller.sync_from_camera(@camera)
      @scene_uniform.update_camera(@camera)
    end

    def log_resource_estimate
      bytes = @resources.estimated_buffer_bytes
      level = bytes > GPU_MEMORY_WARNING_BYTES ? :warn : :info
      @logger.public_send(level, "GPU buffer estimate: #{ByteSize.format(bytes)}")
    end

    def fps_log_message(frame_stats)
      message = "fps: #{@last_fps}"
      return message unless frame_stats

      format(
        "%<message>s frame_ms p50=%<p50>.2f p95=%<p95>.2f p99=%<p99>.2f",
        message: message,
        p50: frame_stats.fetch(:p50_ms),
        p95: frame_stats.fetch(:p95_ms),
        p99: frame_stats.fetch(:p99_ms)
      )
    end

    def update_window_title
      return unless @window.respond_to?(:title=)

      parts = ["3dgc_viewer"]
      parts << @scene_label if @scene_label
      parts << "#{@resources.gaussian_count} gaussians" if @resources
      parts << "#{@last_fps} FPS" if @last_fps
      @window.title = parts.join(" - ")
    end

    def reload_changed_scene
      return unless @scene_path

      mtime = safe_mtime(@scene_path)
      return unless mtime && @scene_mtime && mtime > @scene_mtime

      @logger.info("detected file change; reloading #{@scene_path}")
      @scene_mtime = mtime unless reload_scene
    end

    def safe_mtime(path)
      File.mtime(path)
    rescue SystemCallError
      nil
    end

    def add_recent_file(path)
      expanded = File.expand_path(path)
      @recent_files.delete(expanded)
      @recent_files.unshift(expanded)
      @recent_files = @recent_files.first(10)
      @recent_files_store&.save(@recent_files)
    rescue SystemCallError => e
      @logger.warn("recent file history update failed: #{e.message}")
    end

    def sync_render_size_to_window
      width, height = @window.framebuffer_size
      @render_width = positive_int(width)
      @render_height = positive_int(height)
    end

    def framebuffer_visible?
      width, height = @window.framebuffer_size
      width.to_i.positive? && height.to_i.positive?
    rescue SystemCallError
      false
    end

    def align_copy_bytes_per_row(row_bytes)
      ((row_bytes + 255) / 256) * 256
    end

    def read_render_texture_rows
      raise WgpuError, "GPU is not initialized" unless @device && @queue && @render_texture

      row_bytes = @render_width * 4
      bytes_per_row = align_copy_bytes_per_row(row_bytes)
      data = @queue.read_texture(
        source: {texture: @render_texture},
        data_layout: {
          offset: 0,
          bytes_per_row: bytes_per_row,
          rows_per_image: @render_height
        },
        size: {
          width: @render_width,
          height: @render_height,
          depth_or_array_layers: 1
        },
        device: @device
      )
      [data, row_bytes, bytes_per_row]
    end

    def positive_int(value)
      [value.to_i, 1].max
    end

    def fnv1a32(bytes)
      hash = 0x811c9dc5
      bytes.each_byte do |byte|
        hash ^= byte
        hash = (hash * 0x01000193) & 0xffffffff
      end
      hash
    end

    def configure_surface
      width, height = @window.framebuffer_size
      width = [width, 1].max
      height = [height, 1].max
      caps = @surface.capabilities(@adapter)
      @surface_format = choose_surface_format(caps[:formats])
      @present_mode = choose_present_mode(caps[:present_modes])
      @alpha_mode = caps[:alpha_modes].first || :auto
      @surface.configure(
        device: @device,
        format: @surface_format,
        usage: :render_attachment,
        width: width,
        height: height,
        present_mode: @present_mode,
        alpha_mode: @alpha_mode
      )
      log_surface_configuration
    end

    def log_surface_configuration
      key = [@surface_format, @present_mode, @alpha_mode]
      return if @logged_surface_configuration == key

      @logger.info("Surface format: #{@surface_format} present_mode=#{@present_mode} alpha_mode=#{@alpha_mode}")
      @logged_surface_configuration = key
    end

    def choose_surface_format(formats)
      preferred = %i[rgba8_unorm bgra8_unorm]
      preferred.find { |format| formats.include?(format) } ||
        formats.find { |format| !format.to_s.include?("srgb") } ||
        formats.first ||
        :bgra8_unorm
    end

    def choose_present_mode(modes)
      modes = Array(modes)
      return @requested_present_mode if @requested_present_mode && modes.include?(@requested_present_mode)

      if @requested_present_mode
        fallback = modes.first || :fifo
        @logger.warn(
          "requested present mode #{@requested_present_mode.inspect} is unavailable; " \
          "using #{fallback.inspect}"
        )
        return fallback
      end

      modes.first || :fifo
    end

    def create_render_targets
      recreate_depth_target
      recreate_render_texture
    end

    def recreate_render_texture
      @render_texture_view&.release if @render_texture_view&.respond_to?(:release)
      @render_texture_sampler&.release if @render_texture_sampler&.respond_to?(:release)
      @render_texture&.release if @render_texture&.respond_to?(:release)

      @render_texture = @device.create_texture(
        label: "Render Texture",
        size: {width: @render_width, height: @render_height, depth_or_array_layers: 1},
        format: :rgba8_unorm,
        usage: %i[storage_binding texture_binding copy_src]
      )
      @render_texture_view = @render_texture.create_view
      @render_texture_sampler = @device.create_sampler(
        label: "Render Texture Sampler",
        address_mode_u: :clamp_to_edge,
        address_mode_v: :clamp_to_edge,
        address_mode_w: :clamp_to_edge,
        mag_filter: :linear,
        min_filter: :nearest,
        mipmap_filter: :nearest
      )
    end

    def recreate_depth_target
      @depth_texture_view&.release if @depth_texture_view&.respond_to?(:release)
      @depth_texture&.release if @depth_texture&.respond_to?(:release)

      width, height = @window.framebuffer_size
      width = [width, 1].max
      height = [height, 1].max

      @depth_texture = @device.create_texture(
        label: "Depth Texture",
        size: {width: width, height: height, depth_or_array_layers: 1},
        format: :depth32_float,
        usage: %i[render_attachment texture_binding]
      )
      @depth_texture_view = @depth_texture.create_view
    end

    def create_gpu_scene
      @resources.release
      @resources = build_gaussian_resources(Gaussian::GaussianSet.new(kind: :gaussian3d, items: []))
      @resource_generation += 1
      @scene_uniform.update_screen_size(@render_width, @render_height)
      @scene_uniform.update_camera(@camera)
      @scene_uniform.update_gaussian_count(@resources.gaussian_count)
      @scene_uniform_buffer = @device.create_buffer_with_data(
        label: "Scene Uniform Buffer",
        data: @scene_uniform.pack,
        usage: %i[uniform copy_dst]
      )
    end

    def create_passes
      shader_loader = ShaderLoader.new(@device, cache_sources: !@shader_dev)
      assign_passes(build_passes(shader_loader))
      @shader_loader = shader_loader
    rescue StandardError
      shader_loader&.release
      raise
    end

    def request_adapter!
      adapter = @instance.request_adapter(power_preference: @power_preference, compatible_surface: @surface)
      return adapter if adapter

      raise WgpuError,
        "no suitable GPU adapter found for power_preference=#{@power_preference.inspect} " \
        "on #{LibraryLocator.platform}"
    end

    def request_device!
      device = @adapter.request_device
      return device if device

      details = @adapter.respond_to?(:info) ? " for adapter #{@adapter.info.inspect}" : ""
      raise WgpuError, "failed to request GPU device#{details}"
    end

    def build_passes(shader_loader)
      passes = {}
      passes[:preprocess] = Passes::PreprocessPass.new(
        device: @device,
        resources: @resources,
        scene_uniform_buffer: @scene_uniform_buffer,
        scene_type: @scene_type,
        shader_loader: shader_loader
      )
      passes[:prefix_scan] = Passes::PrefixScanPass.new(device: @device, resources: @resources, shader_loader: shader_loader)
      passes[:duplicate] = Passes::DuplicatePass.new(device: @device, resources: @resources, shader_loader: shader_loader)
      passes[:radix_sort] = Passes::RadixSortPass.new(device: @device, resources: @resources, shader_loader: shader_loader)
      passes[:tile_range] = Passes::TileRangePass.new(device: @device, resources: @resources, shader_loader: shader_loader)
      passes[:tile_render] = Passes::TileRenderPass.new(
        device: @device,
        resources: @resources,
        scene_uniform_buffer: @scene_uniform_buffer,
        render_texture_view: @render_texture_view,
        shader_loader: shader_loader
      )
      passes[:screen_blit] = Passes::ScreenBlitPass.new(
        device: @device,
        resources: @resources,
        render_texture_view: @render_texture_view,
        render_texture_sampler: @render_texture_sampler,
        surface_format: @surface_format,
        depth_format: :depth32_float,
        shader_loader: shader_loader
      )
      passes[:axis] = Passes::AxisPass.new(
        device: @device,
        resources: @resources,
        scene_uniform_buffer: @scene_uniform_buffer,
        surface_format: @surface_format,
        axis_length: axis_length_for_bounds(@scene_bounds),
        shader_loader: shader_loader
      )
      passes
    rescue StandardError
      passes.each_value { |pass| pass.release if pass.respond_to?(:release) }
      raise
    end

    def assign_passes(passes)
      @preprocess_pass = passes[:preprocess]
      @prefix_scan_pass = passes[:prefix_scan]
      @duplicate_pass = passes[:duplicate]
      @radix_sort_pass = passes[:radix_sort]
      @tile_range_pass = passes[:tile_range]
      @tile_render_pass = passes[:tile_render]
      @screen_blit_pass = passes[:screen_blit]
      @axis_pass = passes[:axis]
    end

    def release_passes
      PASS_IVARS.each do |ivar|
        pass = instance_variable_get(ivar)
        pass.release if pass.respond_to?(:release)
      end
    end

    def axis_length_for_bounds(bounds)
      return Passes::AxisPass::DEFAULT_AXIS_LENGTH if bounds.nil? || bounds.empty?

      [bounds.radius * 1.25, Passes::AxisPass::MIN_AXIS_LENGTH].max
    end

    def render_gpu_frame
      tile_pipeline_ran = false
      @queue.write_buffer(@resources.visible_count_buffer, 0, BinaryPack.u32(0))
      frame_texture = @surface.current_texture
      frame_view = frame_texture.create_view
      encoder = @device.create_command_encoder(label: "Frame Encoder")

      if @scene_dirty || Scene.dynamic?(@scene_type)
        if @resources.gaussian_count.zero?
          @tile_range_pass.encode(encoder, clear_only: true)
          @tile_render_pass.encode(encoder)
        else
          @preprocess_pass.encode(encoder)
          @prefix_scan_pass.encode(encoder)
          @duplicate_pass.encode(encoder)
          @radix_sort_pass.encode(encoder)
          @tile_range_pass.encode(encoder)
          @tile_render_pass.encode(encoder)
          tile_pipeline_ran = true
        end
        @scene_dirty = false
      end

      @screen_blit_pass.encode(encoder, surface_texture_view: frame_view, depth_texture_view: @depth_texture_view)
      @axis_pass.encode(encoder, surface_texture_view: frame_view) if @show_axis
      @queue.submit([encoder.finish])
      @surface.present
      overflow_resized = poll_pair_overflow_readback
      start_pair_overflow_readback if tile_pipeline_ran && !overflow_resized
    rescue ::WGPU::SurfaceError => e
      @logger.warn("surface frame skipped: #{e.message}")
      configure_surface
    ensure
      frame_view&.release if frame_view&.respond_to?(:release)
      frame_texture&.release if frame_texture&.respond_to?(:release)
    end

    def poll_pair_overflow_readback
      readback = @pair_overflow_readback
      return false unless readback
      return false unless readback[:task].complete?

      @pair_overflow_readback = nil
      readback[:task].value
      data = readback[:staging].read_mapped_data(offset: 0, size: 16)
      readback[:staging].unmap
      readback[:staging].release if readback[:staging].respond_to?(:release)
      return false unless readback[:generation] == @resource_generation

      raw_total_pairs, sort_pair_count, visible_count, overflow = data.unpack("L<4")
      return false if overflow.to_i.zero? && raw_total_pairs.to_i <= readback[:max_pairs]

      next_max_pairs = GaussianResources.next_pair_capacity(raw_total_pairs, readback[:max_pairs])
      @logger.warn(
        "pair buffer overflow: raw_total_pairs=#{raw_total_pairs}, " \
        "sort_pair_count=#{sort_pair_count}, visible_count=#{visible_count}, " \
        "max_pairs=#{readback[:max_pairs]}; resizing to #{next_max_pairs}"
      )
      replace_gaussians(@resources.gaussian_set, max_pairs: next_max_pairs, auto_fit: false)
      true
    rescue StandardError => e
      @logger.warn("pair overflow readback failed: #{e.message}")
      release_pair_overflow_readback(readback)
      @pair_overflow_readback = nil
      false
    end

    def start_pair_overflow_readback
      return unless @resources.gaussian_count.positive?
      return if @pair_overflow_readback

      staging = ::WGPU::Buffer.new(
        @device,
        label: "Total Pairs Readback",
        size: 16,
        usage: %i[map_read copy_dst]
      )
      encoder = ::WGPU::CommandEncoder.new(@device, label: "Pair Overflow Readback Encoder")
      encoder.copy_buffer_to_buffer(source: @resources.total_pairs_buffer, destination: staging, size: 16)
      @queue.submit([encoder.finish])
      @pair_overflow_readback = {
        staging: staging,
        task: staging.map_async(:read),
        max_pairs: @resources.max_pairs,
        generation: @resource_generation
      }
    rescue StandardError => e
      @logger.warn("pair overflow readback start failed: #{e.message}")
      staging&.release if staging&.respond_to?(:release)
      @pair_overflow_readback = nil
    end

    def release_pair_overflow_readback(readback)
      return unless readback

      staging = readback[:staging]
      begin
        staging&.unmap if staging&.respond_to?(:unmap)
      rescue StandardError
        nil
      end
      staging&.release if staging&.respond_to?(:release)
    rescue StandardError
      nil
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
