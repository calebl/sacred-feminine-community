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
    upload = source_image.write_to_buffer(".png")
    user = users.admin
    user.avatar.attach(io: StringIO.new(upload), filename: "avatar.png", content_type: "image/png")

    transformations = user.avatar.variant(:display).variation.transformations
    assert_equal [ 200, 200, { sharpen: true } ], transformations[:resize_to_fill]
    assert_nil transformations[:sharpen]

    display = Vips::Image.new_from_buffer(user.avatar.variant(:display).processed.download, "")
    sharpen_mask = Vips::Image.new_from_array(
      [ [ -1, -1, -1 ], [ -1, 32, -1 ], [ -1, -1, -1 ] ],
      24
    )
    expected = Vips::Image.thumbnail_buffer(upload, 200, height: 200, crop: :centre)
      .conv(sharpen_mask, precision: :integer)

    assert_equal [ 200, 200 ], [ display.width, display.height ]
    assert_equal 0, (display - expected).abs.max
  end
end
