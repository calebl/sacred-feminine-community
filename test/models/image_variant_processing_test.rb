require "test_helper"

class ImageVariantProcessingTest < ActiveSupport::TestCase
  # A noisy source image so resizing and sharpening produce measurable output.
  def source_image
    Vips::Image.gaussnoise(120, 90).cast(:uchar).bandjoin([ Vips::Image.xyz(120, 90)[0].cast(:uchar), Vips::Image.black(120, 90) ])
  end

  { "jpeg" => ".jpg", "png" => ".png", "gif" => ".gif", "webp" => ".webp", "tiff" => ".tif" }.each do |format, suffix|
    test "generates a resized variant from a #{format} upload" do
      blob = ActiveStorage::Blob.create_and_upload!(
        io: StringIO.new(source_image.write_to_buffer(suffix)),
        filename: "sample#{suffix}"
      )

      variant = blob.variant(resize_to_limit: [ 40, 40 ]).processed
      image = Vips::Image.new_from_buffer(variant.download, "")

      assert_equal [ 40, 30 ], [ image.width, image.height ]
    end
  end

  test "avatar display variant is sharpened like image_processing 1.x thumbnails" do
    user = users.admin
    user.avatar.attach(io: StringIO.new(source_image.write_to_buffer(".png")), filename: "avatar.png", content_type: "image/png")

    assert_equal true, user.avatar.variant(:display).variation.transformations[:sharpen]

    display = Vips::Image.new_from_buffer(user.avatar.variant(:display).processed.download, "")
    unsharpened = Vips::Image.new_from_buffer(
      user.avatar.variant(resize_to_fill: [ 200, 200 ], sharpen: false).processed.download, ""
    )

    assert_equal [ 200, 200 ], [ display.width, display.height ]
    assert_not_equal unsharpened.write_to_buffer(".png"), display.write_to_buffer(".png")
  end
end
