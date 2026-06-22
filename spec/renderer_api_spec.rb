# frozen_string_literal: true

require "spec_helper"

RSpec.describe "ThreeDgcViewer.render" do
  it "delegates to screenshot batch mode" do
    expect(ThreeDgcViewer::App).to receive(:run).with([
      "--file", "scene.ply",
      "--screenshot", "frame.ppm",
      "--hidden",
      "--width", "640",
      "--height", "360",
      "--render-width", "320",
      "--render-height", "180",
      "--render-scale", "0.5",
      "--max-pairs", "1024",
      "--background-color", "#112233",
      "--transparent-background",
      "--exposure", "1.5",
      "--gamma", "2.2",
      "--brightness", "0.1",
      "--contrast", "1.2",
      "--opacity-threshold", "0.01",
      "--scale-multiplier", "0.75",
      "--sh-degree", "1",
      "--max-gaussians", "123",
      "--max-file-bytes", "456",
      "--max-gpu-buffer-bytes", "789",
      "--camera", "1,2,3:4,5,6:0,1,0",
      "--eye", "1.0,2.0,3.0",
      "--target", "4.0,5.0,6.0",
      "--up", "0.0,1.0,0.0",
      "--fov", "50",
      "--znear", "0.2",
      "--zfar", "2000",
      "--time", "0.25",
      "--time-speed", "2.0",
      "--time-range", "0.1,0.9",
      "--pause",
      "--turntable-speed", "15",
      "--power-preference", "low-power",
      "--present-mode", "fifo",
      "--no-axis",
      "--quality", "fast",
      "--low-vram",
      "--camera-preset", "camera.json",
      "--assert-render-nonzero"
    ]).and_return(0)

    result = ThreeDgcViewer.render(
      "scene.ply",
      output: "frame.ppm",
      width: 640,
      height: 360,
      render_width: 320,
      render_height: 180,
      render_scale: 0.5,
      max_pairs: 1024,
      background_color: "#112233",
      transparent_background: true,
      exposure: 1.5,
      gamma: 2.2,
      brightness: 0.1,
      contrast: 1.2,
      opacity_threshold: 0.01,
      scale_multiplier: 0.75,
      sh_degree: 1,
      max_gaussians: 123,
      max_file_bytes: 456,
      max_gpu_buffer_bytes: 789,
      camera: "1,2,3:4,5,6:0,1,0",
      eye: [1.0, 2.0, 3.0],
      target: [4.0, 5.0, 6.0],
      up: [0.0, 1.0, 0.0],
      fov: 50,
      znear: 0.2,
      zfar: 2000,
      time: 0.25,
      time_speed: 2.0,
      time_range: [0.1, 0.9],
      pause: true,
      turntable_speed: 15,
      power_preference: "low-power",
      present_mode: "fifo",
      show_axis: false,
      quality: :fast,
      low_vram: true,
      camera_preset: "camera.json",
      assert_nonzero: true
    )

    expect(result).to eq(0)
  end

  it "delegates window-synced render size to CLI options" do
    expect(ThreeDgcViewer::App).to receive(:run).with([
      "--file", "scene.ply",
      "--screenshot", "frame.ppm",
      "--hidden",
      "--render-size-window"
    ]).and_return(0)

    result = ThreeDgcViewer.render(
      "scene.ply",
      output: "frame.ppm",
      render_size_window: true
    )

    expect(result).to eq(0)
  end
end
