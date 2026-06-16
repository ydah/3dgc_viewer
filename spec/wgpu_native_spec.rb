# frozen_string_literal: true

require "spec_helper"
require "3dgc_viewer/wgpu/native"

RSpec.describe ThreeDgcViewer::WGPU::Native do
  after do
    described_class.instance_variable_set(:@loaded, false)
  end

  it "includes locator details when wgpu-native fails to load" do
    location = ThreeDgcViewer::LibraryLocator::Location.new(
      path: "/missing/libwgpu_native.so",
      source: :env,
      exists: false
    )
    allow(ThreeDgcViewer::LibraryLocator).to receive(:wgpu_native_location).and_return(location)
    allow(described_class).to receive(:ffi_lib).and_raise(LoadError, "missing library")

    expect { described_class.load! }
      .to raise_error(ThreeDgcViewer::WgpuError, %r{/missing/libwgpu_native\.so.*env.*exists=false.*missing library})
  end
end
