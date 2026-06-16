# frozen_string_literal: true

require "spec_helper"

RSpec.describe ThreeDgcViewer::Camera do
  it "fits a bounding sphere into the camera frustum" do
    camera = described_class.default(width: 1280, height: 720)
    bounds = ThreeDgcViewer::Gaussian::Bounds.new(
      min: [-2.0, -1.0, -3.0],
      max: [2.0, 3.0, 1.0]
    )

    camera.fit_bounds(bounds)

    expect(camera.target).to eq([0.0, 1.0, -1.0])
    expect(camera.znear).to be > 0.0
    expect(camera.zfar).to be > camera.znear
    distance = ThreeDgcViewer::Math3D::Vec3.length(
      ThreeDgcViewer::Math3D::Vec3.sub(camera.eye, camera.target)
    )
    expect(distance).to be > bounds.radius
  end

  it "keeps default aspect finite for invalid dimensions" do
    camera = described_class.default(width: 640, height: 0)

    expect(camera.aspect).to eq(640.0)
    expect(camera.projection_matrix).to all(be_finite)
  end

  it "keeps fit bounds finite for invalid direct camera parameters" do
    camera = described_class.default(width: 1280, height: 720)
    camera.aspect = 0.0
    camera.fovy = 0.0
    bounds = ThreeDgcViewer::Gaussian::Bounds.new(
      min: [1.0, 1.0, 1.0],
      max: [1.0, 1.0, 1.0]
    )

    camera.fit_bounds(bounds)

    expect(camera.eye).to all(be_finite)
    expect(camera.znear).to be_finite
    expect(camera.zfar).to be_finite
    expect(camera.zfar).to be > camera.znear
  end
end

RSpec.describe ThreeDgcViewer::CameraController do
  it "scales zoom speed from scene radius" do
    camera = ThreeDgcViewer::Camera.default(width: 1280, height: 720)
    controller = described_class.new
    controller.sync_from_camera(camera)
    initial_radius = controller.radius

    controller.fit_scene_radius(100.0)
    controller.handle_key(ThreeDgcViewer::Window::Keymap::KEY_Q, true)
    controller.update_camera(camera, 1.0)

    expect(controller.radius).to be < initial_radius
  end

  it "orbits the camera from pointer drag" do
    camera = ThreeDgcViewer::Camera.default(width: 1280, height: 720)
    controller = described_class.new
    initial_eye = camera.eye

    controller.begin_pointer(described_class::POINTER_ORBIT, 100.0, 100.0)
    result = controller.move_pointer(camera, 140.0, 120.0)

    expect(result).to eq(:active)
    expect(camera.eye).not_to eq(initial_eye)
  end

  it "pans the camera target from pointer drag" do
    camera = ThreeDgcViewer::Camera.default(width: 1280, height: 720)
    controller = described_class.new
    initial_target = camera.target

    controller.begin_pointer(described_class::POINTER_PAN, 100.0, 100.0)
    result = controller.move_pointer(camera, 120.0, 150.0)

    expect(result).to eq(:active)
    expect(camera.target).not_to eq(initial_target)
  end

  it "orbits when the camera up vector is parallel to the view direction" do
    camera = ThreeDgcViewer::Camera.default(width: 1280, height: 720)
    camera.eye = [0.0, 10.0, 0.0]
    camera.target = [0.0, 0.0, 0.0]
    camera.up = [0.0, 1.0, 0.0]
    controller = described_class.new

    controller.begin_pointer(described_class::POINTER_ORBIT, 100.0, 100.0)
    result = controller.move_pointer(camera, 100.0, 130.0)

    expect(result).to eq(:active)
    expect(camera.eye[0].abs).to be > 0.0
    expect(camera.eye).to all(be_finite)
  end

  it "pans when the camera up vector is parallel to the view direction" do
    camera = ThreeDgcViewer::Camera.default(width: 1280, height: 720)
    camera.eye = [0.0, 10.0, 0.0]
    camera.target = [0.0, 0.0, 0.0]
    camera.up = [0.0, 1.0, 0.0]
    controller = described_class.new

    controller.begin_pointer(described_class::POINTER_PAN, 100.0, 100.0)
    result = controller.move_pointer(camera, 130.0, 100.0)

    expect(result).to eq(:active)
    expect(camera.target[2].abs).to be > 0.0
    expect(camera.target).to all(be_finite)
  end

  it "zooms from scroll offsets" do
    camera = ThreeDgcViewer::Camera.default(width: 1280, height: 720)
    controller = described_class.new
    controller.sync_from_camera(camera)
    initial_radius = controller.radius

    expect(controller.scroll(camera, 1.0)).to eq(:active)

    controller.sync_from_camera(camera)
    expect(controller.radius).to be < initial_radius
  end

  it "applies turntable rotation around the camera target" do
    camera = ThreeDgcViewer::Camera.default(width: 1280, height: 720)
    controller = described_class.new
    initial_eye = camera.eye

    expect(controller.turntable(camera, Math::PI / 2.0)).to eq(:active)

    expect(camera.eye).not_to eq(initial_eye)
    expect(camera.target).to eq([0.0, 0.0, 0.0])
  end
end
