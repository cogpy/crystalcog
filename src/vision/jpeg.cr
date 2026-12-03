# JPEG decoding in pure Crystal.
#
# Handles Huffman-coded files of three kinds:
#
# - DCT, sequential (SOF0, SOF1), 8 or 12 bits per sample;
# - DCT, progressive (SOF2), 8 bits per sample;
# - lossless (SOF3), 2 to 16 bits per sample, with any of the seven
#   predictors and a point transform;
#
# and arithmetic-coded DCT files, sequential (SOF9) or progressive
# (SOF10), 8 bits per sample, with the conditioning their DAC segments set.
#
# Each may be grayscale or have three components with any sampling
# factors, interleaved or one component per scan, with or without restart
# markers, or four components (CMYK or YCCK, as print workflows write
# them), which are converted to RGB without a colour profile. Samples of
# more than 8 bits are scaled to 8. Arithmetic-coded lossless and 12-bit
# files, hierarchical files and 12-bit progressive files are refused with
# an `ImageError`.
#
# An arithmetic-coded file codes each coefficient as a series of yes/no
# decisions, each in a context that keeps its own estimate of how likely
# yes is and adjusts it as decisions come in. It holds the same
# coefficients a Huffman-coded file would, usually in fewer bytes.
#
# A lossless file codes each sample as its difference from a prediction
# made from the samples to its left, above, and above left.
#
# A progressive file sends each block's coefficients over several scans:
# first by frequency band (spectral selection), and within a band first
# the high bits and then one more bit per scan (successive approximation).
# The coefficients are collected and turned into pixels at the end.

require "./image"

module Vision
  module JPEG
    # Largest image accepted, in pixels.
    MAX_PIXELS = 100_000_000_i64

    # Order in which a block's 64 coefficients are stored.
    ZIGZAG = [
      0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
      12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
      35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
      58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    ]

    # IDCT_BASIS[x * 8 + u] = C(u)/2 * cos((2x + 1) * u * pi / 16)
    IDCT_BASIS = begin
      table = Array(Float64).new(64, 0.0)
      8.times do |x|
        8.times do |u|
          scale = u == 0 ? Math.sqrt(0.125) : 0.5
          table[x * 8 + u] = scale * Math.cos((2 * x + 1) * u * Math::PI / 16)
        end
      end
      table
    end

    # A Huffman table in the canonical form JPEG stores: codes of each
    # length are consecutive, shorter codes first.
    class HuffmanTable
      @min_code = StaticArray(Int32, 17).new(0)
      @max_code = StaticArray(Int32, 17).new(-1)
      @first_symbol = StaticArray(Int32, 17).new(0)

      def initialize(counts : Bytes, @symbols : Bytes)
        code = 0
        index = 0
        (1..16).each do |length|
          count = counts[length - 1].to_i
          if count > 0
            @first_symbol[length] = index
            @min_code[length] = code
            code += count
            index += count
            @max_code[length] = code - 1
          end
          code <<= 1
        end
        raise ImageError.new("JPEG Huffman table lists more symbols than it stores") if index > @symbols.size
      end

      def decode(reader : BitReader) : Int32
        code = 0
        (1..16).each do |length|
          code = (code << 1) | reader.bit
          if code <= @max_code[length] && @max_code[length] >= 0
            return @symbols[@first_symbol[length] + code - @min_code[length]].to_i
          end
        end
        raise ImageError.new("JPEG data has a code that is in no Huffman table")
      end
    end

    # Reads entropy-coded bits, removing the zero byte stuffed after 0xFF
    # and stopping at a marker.
    class BitReader
      getter position : Int32

      def initialize(@bytes : Bytes, @position : Int32)
        @buffer = 0
        @available = 0
      end

      def bit : Int32
        if @available == 0
          raise ImageError.new("JPEG data ends inside a scan") if @position >= @bytes.size
          byte = @bytes[@position].to_i
          if byte == 0xFF
            following = @position + 1 < @bytes.size ? @bytes[@position + 1].to_i : 0xD9
            if following == 0
              @position += 2
            else
              # A marker: the scan is over. Decoders pad with zero bits.
              byte = 0
            end
          else
            @position += 1
          end
          @buffer = byte
          @available = 8
        end
        @available -= 1
        (@buffer >> @available) & 1
      end

      # `count` bits as a plain number.
      def unsigned(count : Int32) : Int32
        value = 0
        count.times { value = (value << 1) | bit }
        value
      end

      # `count` bits as the signed value JPEG encodes with them.
      def signed(count : Int32) : Int32
        return 0 if count == 0
        value = 0
        count.times { value = (value << 1) | bit }
        value < (1 << (count - 1)) ? value - (1 << count) + 1 : value
      end

      # Drop the bits left in the current byte and step over a restart marker.
      def restart : Nil
        @available = 0
        if @position + 1 < @bytes.size && @bytes[@position] == 0xFF && (0xD0..0xD7).includes?(@bytes[@position + 1])
          @position += 2
        end
      end
    end

    class Component
      getter id : Int32
      getter horizontal : Int32
      getter vertical : Int32
      getter quantization : Int32
      property dc_table = 0
      property ac_table = 0
      property predictor = 0
      # Decoded samples, in whole blocks.
      property plane = Bytes.empty
      property plane_width = 0
      property plane_height = 0
      # Bits per sample.
      property precision = 8
      # Lossless files only: the samples as coded, before the point
      # transform, at full precision; and the point transform.
      property samples = Slice(UInt16).empty
      property point_transform = 0
      # Progressive files only: every block's 64 coefficients, in natural
      # (row by row) order, before dequantization.
      property coefficients = Slice(Int16).empty

      def blocks_wide : Int32
        plane_width // 8
      end

      def initialize(@id, @horizontal, @vertical, @quantization)
      end
    end

    def self.decode(bytes : Bytes) : Image
      unless bytes.size >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8
        raise ImageError.new("not a JPEG file")
      end

      quantization = Hash(Int32, Array(Int32)).new
      dc_tables = Hash(Int32, HuffmanTable).new
      ac_tables = Hash(Int32, HuffmanTable).new
      components = [] of Component
      width = height = 0
      restart_interval = 0
      adobe_transform : Int32? = nil
      adobe = false
      scans = 0
      progressive = false
      lossless = false
      arithmetic = false
      conditioning = Conditioning.new
      precision = 8

      position = 2
      loop do
        # Find the next marker; any number of 0xFF fill bytes may precede it.
        while position < bytes.size && bytes[position] != 0xFF
          position += 1
        end
        while position < bytes.size && bytes[position] == 0xFF
          position += 1
        end
        raise ImageError.new("JPEG ends without an end-of-image marker") if position >= bytes.size
        marker = bytes[position].to_i
        position += 1

        case marker
        when 0xD9                   then break # end of image
        when 0x00, 0x01, 0xD0..0xD8 then next  # stuffing, TEM, stray restart or SOI
        end

        raise ImageError.new("truncated JPEG segment") if position + 2 > bytes.size
        length = (bytes[position].to_i << 8) | bytes[position + 1].to_i
        raise ImageError.new("truncated JPEG segment") if length < 2 || position + length > bytes.size
        segment = bytes[position + 2, length - 2]
        position += length

        case marker
        when 0xDB then read_quantization(segment, quantization)
        when 0xC4 then read_huffman(segment, dc_tables, ac_tables)
        when 0xC0, 0xC1, 0xC2, 0xC3, 0xC9, 0xCA
          progressive = marker == 0xC2 || marker == 0xCA
          lossless = marker == 0xC3
          arithmetic = marker == 0xC9 || marker == 0xCA
          raise ImageError.new("JPEG has more than one frame") unless components.empty?
          raise ImageError.new("truncated JPEG frame header") if segment.size < 6
          precision = segment[0].to_i
          if lossless
            unless (2..16).includes?(precision)
              raise ImageError.new("lossless JPEG with #{precision} bits per sample is not valid (2 to 16)")
            end
          elsif arithmetic && precision == 12
            raise ImageError.new("12-bit arithmetic-coded JPEG is not supported")
          elsif progressive && precision == 12
            raise ImageError.new("12-bit progressive JPEG is not supported")
          elsif precision != 8 && precision != 12
            raise ImageError.new("JPEG with #{precision} bits per sample is not supported (8 or 12, or 2 to 16 when lossless)")
          end
          height = (segment[1].to_i << 8) | segment[2].to_i
          width = (segment[3].to_i << 8) | segment[4].to_i
          count = segment[5].to_i
          raise ImageError.new("JPEG size #{width}x#{height} is not valid") unless width > 0 && height > 0
          raise ImageError.new("JPEG is too large") if width.to_i64 * height > MAX_PIXELS
          unless count == 1 || count == 3 || count == 4
            raise ImageError.new("JPEG with #{count} components is not supported (one, three or four only)")
          end
          raise ImageError.new("truncated JPEG frame header") if segment.size < 6 + count * 3
          count.times do |i|
            factors = segment[7 + i * 3].to_i
            component = Component.new(segment[6 + i * 3].to_i, factors >> 4, factors & 15, segment[8 + i * 3].to_i)
            unless (1..4).includes?(component.horizontal) && (1..4).includes?(component.vertical)
              raise ImageError.new("JPEG sampling factor out of range")
            end
            component.precision = precision
            components << component
          end
        when 0xC5, 0xC6, 0xC7, 0xCD, 0xCE, 0xCF
          raise ImageError.new("hierarchical JPEG is not supported")
        when 0xCB
          raise ImageError.new("arithmetic-coded lossless JPEG is not supported")
        when 0xCC then read_conditioning(segment, conditioning)
        when 0xDD
          raise ImageError.new("truncated JPEG restart interval") if segment.size < 2
          restart_interval = (segment[0].to_i << 8) | segment[1].to_i
        when 0xEE
          # Adobe: the last byte says whether three components are YCbCr.
          if segment.size >= 12 && String.new(segment[0, 5]) == "Adobe"
            adobe = true
            adobe_transform = segment[11].to_i
          end
        when 0xDA
          raise ImageError.new("JPEG scan comes before its frame header") if components.empty?
          if scans == 0
            prepare_planes(components, width, height, lossless)
            if progressive || arithmetic
              components.each do |component|
                component.coefficients = Slice(Int16).new(component.plane_width * component.plane_height)
              end
            end
          end
          position = if arithmetic
                       decode_arithmetic_scan(bytes, position, segment, components, conditioning,
                         restart_interval, width, height, progressive)
                     elsif lossless
                       decode_lossless_scan(bytes, position, segment, components, dc_tables,
                         restart_interval, width, height)
                     elsif progressive
                       decode_progressive_scan(bytes, position, segment, components, dc_tables, ac_tables,
                         restart_interval, width, height)
                     else
                       decode_scan(bytes, position, segment, components, quantization, dc_tables, ac_tables,
                         restart_interval, width, height)
                     end
          scans += 1
        end
      end

      raise ImageError.new("JPEG has no image data") if scans == 0
      reconstruct(components, quantization) if progressive || arithmetic
      settle_samples(components) if lossless
      assemble(components, width, height, adobe_transform, adobe)
    end

    private def self.read_quantization(segment : Bytes, tables : Hash(Int32, Array(Int32))) : Nil
      position = 0
      while position < segment.size
        precision = segment[position] >> 4
        id = (segment[position] & 15).to_i
        position += 1
        size = precision == 0 ? 64 : 128
        raise ImageError.new("truncated JPEG quantization table") if position + size > segment.size
        table = Array(Int32).new(64, 0)
        64.times do |i|
          table[i] = if precision == 0
                       segment[position + i].to_i
                     else
                       (segment[position + i * 2].to_i << 8) | segment[position + i * 2 + 1].to_i
                     end
        end
        tables[id] = table
        position += size
      end
    end

    private def self.read_huffman(segment : Bytes, dc_tables : Hash(Int32, HuffmanTable),
                                  ac_tables : Hash(Int32, HuffmanTable)) : Nil
      position = 0
      while position < segment.size
        raise ImageError.new("truncated JPEG Huffman table") if position + 17 > segment.size
        table_class = segment[position] >> 4
        id = (segment[position] & 15).to_i
        counts = segment[position + 1, 16]
        total = counts.sum(&.to_i)
        raise ImageError.new("truncated JPEG Huffman table") if position + 17 + total > segment.size
        table = HuffmanTable.new(counts, segment[position + 17, total])
        (table_class == 0 ? dc_tables : ac_tables)[id] = table
        position += 17 + total
      end
    end

    # A DCT file's planes are whole blocks of 8 by 8; a lossless file's
    # are whole MCUs, each a sample of every component at its sampling.
    private def self.prepare_planes(components : Array(Component), width : Int32, height : Int32,
                                    lossless : Bool = false) : Nil
      h_max = components.max_of(&.horizontal)
      v_max = components.max_of(&.vertical)
      block = lossless ? 1 : 8
      mcus_wide = (width + block * h_max - 1) // (block * h_max)
      mcus_high = (height + block * v_max - 1) // (block * v_max)
      components.each do |component|
        component.plane_width = mcus_wide * component.horizontal * block
        component.plane_height = mcus_high * component.vertical * block
        component.plane = Bytes.new(component.plane_width * component.plane_height)
        component.samples = Slice(UInt16).new(component.plane_width * component.plane_height) if lossless
      end
    end

    # One scan of a lossless file. Returns the position after it.
    #
    # The scan header's spectral start is the predictor and its low bit
    # position the point transform. Each sample is coded as its difference
    # from a prediction, its size by the component's DC table:
    #
    #   1: left   2: above   3: above left   4: left + above - above left
    #   5: left + (above - above left) / 2   6: above + (left - above left) / 2
    #   7: (left + above) / 2
    #
    # The first sample, and the first after each restart, is predicted as
    # half the sample range; the rest of that line from the left, and the
    # first sample of each later line from above.
    private def self.decode_lossless_scan(bytes : Bytes, position : Int32, header : Bytes, components : Array(Component),
                                          dc_tables : Hash(Int32, HuffmanTable), restart_interval : Int32,
                                          width : Int32, height : Int32) : Int32
      raise ImageError.new("truncated JPEG scan header") if header.size < 1
      count = header[0].to_i
      raise ImageError.new("truncated JPEG scan header") if header.size < 1 + count * 2 + 3
      scan = Array(Component).new(count) do |i|
        id = header[1 + i * 2].to_i
        component = components.find { |candidate| candidate.id == id } ||
                    raise ImageError.new("JPEG scan names component #{id}, which the frame does not have")
        component.dc_table = header[2 + i * 2].to_i >> 4
        component
      end
      raise ImageError.new("JPEG scan has no components") if scan.empty?
      predictor = header[1 + count * 2].to_i
      raise ImageError.new("lossless JPEG predictor #{predictor} is not valid (1 to 7)") unless (1..7).includes?(predictor)
      point_transform = header[3 + count * 2].to_i & 15
      tables = scan.map do |component|
        dc_tables[component.dc_table]? || raise ImageError.new("JPEG scan uses a DC table that was not defined")
      end
      scan.each do |component|
        component.point_transform = point_transform
        if point_transform >= component.precision
          raise ImageError.new("lossless JPEG point transform #{point_transform} is too large")
        end
      end

      h_max = components.max_of(&.horizontal)
      v_max = components.max_of(&.vertical)
      reader = BitReader.new(bytes, position)
      # Per component: whether the next sample starts afresh, and the line
      # that counts as the first.
      fresh = Array(Bool).new(scan.size, true)
      first_line = Array(Int32).new(scan.size, 0)

      if scan.size == 1
        component = scan.first
        units_wide = (width * component.horizontal + h_max - 1) // h_max
        units_high = (height * component.vertical + v_max - 1) // v_max
      else
        units_wide = (width + h_max - 1) // h_max
        units_high = (height + v_max - 1) // v_max
      end

      unit = 0
      units_high.times do |unit_y|
        units_wide.times do |unit_x|
          restarting = restart_interval > 0 && unit > 0 && unit % restart_interval == 0
          reader.restart if restarting
          unit += 1

          scan.each_with_index do |component, i|
            across = scan.size == 1 ? 1 : component.horizontal
            down = scan.size == 1 ? 1 : component.vertical
            if restarting
              fresh[i] = true
              first_line[i] = unit_y * down
            end
            down.times do |dy|
              across.times do |dx|
                y = unit_y * down + dy
                x = unit_x * across + dx
                prediction = lossless_prediction(component, predictor, x, y, fresh[i], y == first_line[i])
                fresh[i] = false
                size = tables[i].decode(reader)
                raise ImageError.new("lossless JPEG difference is too large") if size > 16
                difference = size == 16 ? 32768 : reader.signed(size)
                component.samples[y * component.plane_width + x] = ((prediction + difference) & 0xFFFF).to_u16
              end
            end
          end
        end
      end
      reader.position
    end

    private def self.lossless_prediction(component : Component, predictor : Int32, x : Int32, y : Int32,
                                         fresh : Bool, first_line : Bool) : Int32
      return 1 << (component.precision - component.point_transform - 1) if fresh
      samples = component.samples
      row = y * component.plane_width
      return samples[row + x - 1].to_i if first_line
      above = samples[row - component.plane_width + x].to_i
      return above if x == 0
      left = samples[row + x - 1].to_i
      corner = samples[row - component.plane_width + x - 1].to_i
      case predictor
      when 1 then left
      when 2 then above
      when 3 then corner
      when 4 then left + above - corner
      when 5 then left + ((above - corner) >> 1)
      when 6 then above + ((left - corner) >> 1)
      else        (left + above) >> 1
      end
    end

    # Lossless files: undo the point transform and bring the samples to
    # 8 bits.
    private def self.settle_samples(components : Array(Component)) : Nil
      components.each do |component|
        top = (1 << component.precision) - 1
        plane = component.plane
        component.samples.each_with_index do |sample, i|
          value = Math.min(sample.to_i << component.point_transform, top)
          plane[i] = component.precision == 8 ? value.to_u8 : ((value * 255 + top // 2) // top).to_u8
        end
      end
    end

    # Decode one scan and return the position just after its data.
    private def self.decode_scan(bytes : Bytes, position : Int32, header : Bytes, components : Array(Component),
                                 quantization : Hash(Int32, Array(Int32)), dc_tables : Hash(Int32, HuffmanTable),
                                 ac_tables : Hash(Int32, HuffmanTable), restart_interval : Int32,
                                 width : Int32, height : Int32) : Int32
      raise ImageError.new("truncated JPEG scan header") if header.size < 1
      count = header[0].to_i
      raise ImageError.new("truncated JPEG scan header") if header.size < 1 + count * 2 + 3
      scan = Array(Component).new(count) do |i|
        id = header[1 + i * 2].to_i
        component = components.find { |candidate| candidate.id == id } ||
                    raise ImageError.new("JPEG scan names component #{id}, which the frame does not have")
        tables = header[2 + i * 2].to_i
        component.dc_table = tables >> 4
        component.ac_table = tables & 15
        component.predictor = 0
        component
      end
      raise ImageError.new("JPEG scan has no components") if scan.empty?

      h_max = components.max_of(&.horizontal)
      v_max = components.max_of(&.vertical)
      reader = BitReader.new(bytes, position)
      coefficients = StaticArray(Int32, 64).new(0)
      workspace = StaticArray(Float64, 64).new(0.0)

      # Each unit of an interleaved scan holds every component's blocks for
      # one 8*h_max by 8*v_max area. A scan of one component is just its
      # blocks in row order, covering the image and no more.
      if scan.size == 1
        component = scan.first
        units_wide = (width * component.horizontal + 8 * h_max - 1) // (8 * h_max)
        units_high = (height * component.vertical + 8 * v_max - 1) // (8 * v_max)
      else
        units_wide = (width + 8 * h_max - 1) // (8 * h_max)
        units_high = (height + 8 * v_max - 1) // (8 * v_max)
      end

      unit = 0
      units_high.times do |unit_y|
        units_wide.times do |unit_x|
          if restart_interval > 0 && unit > 0 && unit % restart_interval == 0
            reader.restart
            scan.each { |component| component.predictor = 0 }
          end
          unit += 1

          scan.each do |component|
            dc = dc_tables[component.dc_table]? || raise ImageError.new("JPEG scan uses a DC table that was not defined")
            ac = ac_tables[component.ac_table]? || raise ImageError.new("JPEG scan uses an AC table that was not defined")
            table = quantization[component.quantization]? ||
                    raise ImageError.new("JPEG component uses a quantization table that was not defined")
            across = scan.size == 1 ? 1 : component.horizontal
            down = scan.size == 1 ? 1 : component.vertical
            down.times do |block_y|
              across.times do |block_x|
                decode_block(reader, component, dc, ac, table, pointerof(coefficients))
                inverse_dct(pointerof(coefficients), pointerof(workspace), component,
                  (unit_x * across + block_x) * 8, (unit_y * down + block_y) * 8)
              end
            end
          end
        end
      end
      reader.position
    end

    private def self.decode_block(reader : BitReader, component : Component, dc : HuffmanTable, ac : HuffmanTable,
                                  table : Array(Int32), coefficients : Pointer(StaticArray(Int32, 64))) : Nil
      block = coefficients.value.to_unsafe
      64.times { |i| block[i] = 0 }

      size = dc.decode(reader)
      raise ImageError.new("JPEG DC coefficient is too large") if size > component.precision + 3
      component.predictor &+= reader.signed(size)
      block[0] = component.predictor &* table[0]

      index = 1
      while index < 64
        symbol = ac.decode(reader)
        run = symbol >> 4
        size = symbol & 15
        if size == 0
          break unless run == 15 # end of block
          index += 16            # sixteen zeros
          next
        end
        index += run
        raise ImageError.new("JPEG block has more than 64 coefficients") if index > 63
        block[ZIGZAG[index]] = reader.signed(size) * table[index]
        index += 1
      end
    end

    # One scan of a progressive file: the bits `low` and above (or just bit
    # `low`, when `high` says the higher ones came earlier) of coefficients
    # `first..last` for the scan's components. Returns the position after it.
    private def self.decode_progressive_scan(bytes : Bytes, position : Int32, header : Bytes,
                                             components : Array(Component), dc_tables : Hash(Int32, HuffmanTable),
                                             ac_tables : Hash(Int32, HuffmanTable), restart_interval : Int32,
                                             width : Int32, height : Int32) : Int32
      raise ImageError.new("truncated JPEG scan header") if header.size < 1
      count = header[0].to_i
      raise ImageError.new("truncated JPEG scan header") if header.size < 1 + count * 2 + 3
      scan = Array(Component).new(count) do |i|
        id = header[1 + i * 2].to_i
        component = components.find { |candidate| candidate.id == id } ||
                    raise ImageError.new("JPEG scan names component #{id}, which the frame does not have")
        tables = header[2 + i * 2].to_i
        component.dc_table = tables >> 4
        component.ac_table = tables & 15
        component.predictor = 0
        component
      end
      raise ImageError.new("JPEG scan has no components") if scan.empty?

      first = header[1 + count * 2].to_i
      last = header[2 + count * 2].to_i
      high = header[3 + count * 2].to_i >> 4
      low = header[3 + count * 2].to_i & 15
      unless first <= last && last <= 63 && low <= 13 && (first == 0) == (last == 0)
        raise ImageError.new("JPEG progressive scan has an invalid coefficient range")
      end
      raise ImageError.new("JPEG progressive AC scan must have one component") if first > 0 && scan.size > 1

      h_max = components.max_of(&.horizontal)
      v_max = components.max_of(&.vertical)
      if scan.size == 1
        component = scan.first
        units_wide = (width * component.horizontal + 8 * h_max - 1) // (8 * h_max)
        units_high = (height * component.vertical + 8 * v_max - 1) // (8 * v_max)
      else
        units_wide = (width + 8 * h_max - 1) // (8 * h_max)
        units_high = (height + 8 * v_max - 1) // (8 * v_max)
      end

      reader = BitReader.new(bytes, position)
      # Blocks still to come whose band is entirely zero in this scan.
      end_of_band_run = 0
      unit = 0
      units_high.times do |unit_y|
        units_wide.times do |unit_x|
          if restart_interval > 0 && unit > 0 && unit % restart_interval == 0
            reader.restart
            scan.each { |component| component.predictor = 0 }
            end_of_band_run = 0
          end
          unit += 1

          scan.each do |component|
            across = scan.size == 1 ? 1 : component.horizontal
            down = scan.size == 1 ? 1 : component.vertical
            down.times do |block_y|
              across.times do |block_x|
                index = ((unit_y * down + block_y) * component.blocks_wide + unit_x * across + block_x) * 64
                next if index + 64 > component.coefficients.size
                block = component.coefficients.to_unsafe + index
                if first == 0
                  if high == 0
                    table = dc_tables[component.dc_table]? || raise ImageError.new("JPEG scan uses a DC table that was not defined")
                    size = table.decode(reader)
                    raise ImageError.new("JPEG DC coefficient is too large") if size > 11
                    component.predictor &+= reader.signed(size)
                    block[0] = coefficient(component.predictor << low)
                  elsif reader.bit == 1
                    block[0] = coefficient(block[0].to_i | (1 << low))
                  end
                else
                  table = ac_tables[component.ac_table]? || raise ImageError.new("JPEG scan uses an AC table that was not defined")
                  end_of_band_run = if high == 0
                                      first_ac_pass(reader, table, block, first, last, low, end_of_band_run)
                                    else
                                      refine_ac_pass(reader, table, block, first, last, low, end_of_band_run)
                                    end
                end
              end
            end
          end
        end
      end
      reader.position
    end

    # The arithmetic coder's probability estimates (T.81 Table D.2): for
    # each state, the estimate Qe of the less probable symbol, the state
    # after the more probable symbol, the state after the less probable
    # one, and whether the less probable one makes the two change places.
    # State 113 is an even estimate that never moves, used for signs and
    # correction bits.
    ARITHMETIC_STATES = [
      {0x5a1d, 1, 1, 1}, {0x2586, 2, 14, 0}, {0x1114, 3, 16, 0}, {0x080b, 4, 18, 0},
      {0x03d8, 5, 20, 0}, {0x01da, 6, 23, 0}, {0x00e5, 7, 25, 0}, {0x006f, 8, 28, 0},
      {0x0036, 9, 30, 0}, {0x001a, 10, 33, 0}, {0x000d, 11, 35, 0}, {0x0006, 12, 9, 0},
      {0x0003, 13, 10, 0}, {0x0001, 13, 12, 0}, {0x5a7f, 15, 15, 1}, {0x3f25, 16, 36, 0},
      {0x2cf2, 17, 38, 0}, {0x207c, 18, 39, 0}, {0x17b9, 19, 40, 0}, {0x1182, 20, 42, 0},
      {0x0cef, 21, 43, 0}, {0x09a1, 22, 45, 0}, {0x072f, 23, 46, 0}, {0x055c, 24, 48, 0},
      {0x0406, 25, 49, 0}, {0x0303, 26, 51, 0}, {0x0240, 27, 52, 0}, {0x01b1, 28, 54, 0},
      {0x0144, 29, 56, 0}, {0x00f5, 30, 57, 0}, {0x00b7, 31, 59, 0}, {0x008a, 32, 60, 0},
      {0x0068, 33, 62, 0}, {0x004e, 34, 63, 0}, {0x003b, 35, 32, 0}, {0x002c, 9, 33, 0},
      {0x5ae1, 37, 37, 1}, {0x484c, 38, 64, 0}, {0x3a0d, 39, 65, 0}, {0x2ef1, 40, 67, 0},
      {0x261f, 41, 68, 0}, {0x1f33, 42, 69, 0}, {0x19a8, 43, 70, 0}, {0x1518, 44, 72, 0},
      {0x1177, 45, 73, 0}, {0x0e74, 46, 74, 0}, {0x0bfb, 47, 75, 0}, {0x09f8, 48, 77, 0},
      {0x0861, 49, 78, 0}, {0x0706, 50, 79, 0}, {0x05cd, 51, 48, 0}, {0x04de, 52, 50, 0},
      {0x040f, 53, 50, 0}, {0x0363, 54, 51, 0}, {0x02d4, 55, 52, 0}, {0x025c, 56, 53, 0},
      {0x01f8, 57, 54, 0}, {0x01a4, 58, 55, 0}, {0x0160, 59, 56, 0}, {0x0125, 60, 57, 0},
      {0x00f6, 61, 58, 0}, {0x00cb, 62, 59, 0}, {0x00ab, 63, 61, 0}, {0x008f, 32, 61, 0},
      {0x5b12, 65, 65, 1}, {0x4d04, 66, 80, 0}, {0x412c, 67, 81, 0}, {0x37d8, 68, 82, 0},
      {0x2fe8, 69, 83, 0}, {0x293c, 70, 84, 0}, {0x2379, 71, 86, 0}, {0x1edf, 72, 87, 0},
      {0x1aa9, 73, 87, 0}, {0x174e, 74, 72, 0}, {0x1424, 75, 72, 0}, {0x119c, 76, 74, 0},
      {0x0f6b, 77, 74, 0}, {0x0d51, 78, 75, 0}, {0x0bb6, 79, 77, 0}, {0x0a40, 48, 77, 0},
      {0x5832, 81, 80, 1}, {0x4d1c, 82, 88, 0}, {0x438e, 83, 89, 0}, {0x3bdd, 84, 90, 0},
      {0x34ee, 85, 91, 0}, {0x2eae, 86, 92, 0}, {0x299a, 87, 93, 0}, {0x2516, 71, 86, 0},
      {0x5570, 89, 88, 1}, {0x4ca9, 90, 95, 0}, {0x44d9, 91, 96, 0}, {0x3e22, 92, 97, 0},
      {0x3824, 93, 99, 0}, {0x32b4, 94, 99, 0}, {0x2e17, 86, 93, 0}, {0x56a8, 96, 95, 1},
      {0x4f46, 97, 101, 0}, {0x47e5, 98, 102, 0}, {0x41cf, 99, 103, 0}, {0x3c3d, 100, 104, 0},
      {0x375e, 93, 99, 0}, {0x5231, 102, 105, 0}, {0x4c0f, 103, 106, 0}, {0x4639, 104, 107, 0},
      {0x415e, 99, 103, 0}, {0x5627, 106, 105, 1}, {0x50e7, 107, 108, 0}, {0x4b85, 103, 109, 0},
      {0x5597, 109, 110, 0}, {0x504f, 107, 111, 0}, {0x5a10, 111, 110, 1}, {0x5522, 109, 112, 0},
      {0x59eb, 111, 112, 1}, {0x5a1d, 113, 113, 0},
    ]

    # Decodes binary decisions from an arithmetic-coded scan (T.81 Annex
    # D). Each decision is made in a context, a byte that holds the
    # context's state in ARITHMETIC_STATES and, in its top bit, which
    # symbol is the more probable there.
    #
    # Unlike a Huffman scan, an arithmetic-coded one may be read up to a
    # marker and past it: the coder is fed zero bytes until the scan is over.
    class ArithmeticDecoder
      getter position : Int32

      def initialize(@bytes : Bytes, @position : Int32)
        @c = 0_i64
        @a = 0_i64
        @ct = -16
        @at_marker = false
      end

      def decision(contexts : Bytes, index : Int32) : Int32
        # Renormalize, reading a byte whenever the bits run out (D.2.6).
        while @a < 0x8000
          @ct -= 1
          if @ct < 0
            @c = (@c << 8) | next_byte
            @ct += 8
            if @ct < 0
              # Still reading the first two bytes.
              @ct += 1
              @a = 0x8000_i64 if @ct == 0
            end
          end
          @a <<= 1
        end

        context = contexts[index].to_i
        estimate, after_more, after_less, switch = ARITHMETIC_STATES[context & 0x7F]
        qe = estimate.to_i64
        more = context >> 7
        @a -= qe
        boundary = @a << @ct
        if @c >= boundary
          @c -= boundary
          # The less probable symbol's interval, unless it is the larger one.
          less = @a >= qe
          @a = qe
        else
          return more unless @a < 0x8000
          less = @a < qe
        end
        if less
          contexts[index] = (((more ^ switch) << 7) | after_less).to_u8
          more ^ 1
        else
          contexts[index] = ((more << 7) | after_more).to_u8
          more
        end
      end

      # The next byte of the scan, or zero once its end is reached.
      private def next_byte : Int64
        return 0_i64 if @at_marker || @position >= @bytes.size
        byte = @bytes[@position]
        @position += 1
        return byte.to_i64 unless byte == 0xFF
        while @position < @bytes.size && @bytes[@position] == 0xFF
          @position += 1
        end
        if @position < @bytes.size && @bytes[@position] == 0
          @position += 1
          return 0xFF_i64
        end
        # A marker: leave it for whoever reads on.
        @position -= 1
        @at_marker = true
        0_i64
      end

      # Step over the next restart marker and start coding afresh.
      def restart : Nil
        unless @at_marker
          while @position + 1 < @bytes.size && !(@bytes[@position] == 0xFF && @bytes[@position + 1] != 0 && @bytes[@position + 1] != 0xFF)
            @position += 1
          end
        end
        marker = @position
        while marker < @bytes.size && @bytes[marker] == 0xFF
          marker += 1
        end
        if marker < @bytes.size && (0xD0..0xD7).includes?(@bytes[marker])
          @position = marker + 1
          @at_marker = false
        end
        @c = 0_i64
        @a = 0_i64
        @ct = -16
      end
    end

    # How an arithmetic-coded file conditions its contexts, per table, as
    # its DAC segments set them: for DC, the bounds below which a
    # difference counts as small and above which as large; for AC, the
    # coefficient after which magnitudes are counted in a second set of
    # contexts.
    class Conditioning
      getter dc_low = [0, 0, 0, 0]
      getter dc_high = [1, 1, 1, 1]
      getter ac_split = [5, 5, 5, 5]
    end

    private def self.read_conditioning(segment : Bytes, conditioning : Conditioning) : Nil
      raise ImageError.new("truncated JPEG arithmetic conditioning") unless segment.size.even?
      (0...segment.size).step(2) do |position|
        table_class = segment[position] >> 4
        id = (segment[position] & 15).to_i
        value = segment[position + 1].to_i
        raise ImageError.new("JPEG arithmetic conditioning names table #{id} (0 to 3)") unless id < 4 && table_class < 2
        if table_class == 0
          low = value & 15
          high = value >> 4
          raise ImageError.new("JPEG DC conditioning bounds #{low} and #{high} are not valid") if low > high
          conditioning.dc_low[id] = low
          conditioning.dc_high[id] = high
        else
          raise ImageError.new("JPEG AC conditioning #{value} is not valid (1 to 63)") unless (1..63).includes?(value)
          conditioning.ac_split[id] = value
        end
      end
    end

    # One scan of an arithmetic-coded file, sequential or progressive. The
    # coefficients are collected as a progressive file's are; a sequential
    # scan is the whole band at full precision in one pass. Returns the
    # position after the scan.
    private def self.decode_arithmetic_scan(bytes : Bytes, position : Int32, header : Bytes,
                                            components : Array(Component), conditioning : Conditioning,
                                            restart_interval : Int32, width : Int32, height : Int32,
                                            progressive : Bool) : Int32
      raise ImageError.new("truncated JPEG scan header") if header.size < 1
      count = header[0].to_i
      raise ImageError.new("truncated JPEG scan header") if header.size < 1 + count * 2 + 3
      scan = Array(Component).new(count) do |i|
        id = header[1 + i * 2].to_i
        component = components.find { |candidate| candidate.id == id } ||
                    raise ImageError.new("JPEG scan names component #{id}, which the frame does not have")
        tables = header[2 + i * 2].to_i
        component.dc_table = tables >> 4
        component.ac_table = tables & 15
        unless component.dc_table < 4 && component.ac_table < 4
          raise ImageError.new("JPEG scan uses an arithmetic table other than 0 to 3")
        end
        component.predictor = 0
        component
      end
      raise ImageError.new("JPEG scan has no components") if scan.empty?

      if progressive
        first = header[1 + count * 2].to_i
        last = header[2 + count * 2].to_i
        high = header[3 + count * 2].to_i >> 4
        low = header[3 + count * 2].to_i & 15
        unless first <= last && last <= 63 && low <= 13 && (first == 0) == (last == 0)
          raise ImageError.new("JPEG progressive scan has an invalid coefficient range")
        end
        raise ImageError.new("JPEG progressive AC scan must have one component") if first > 0 && scan.size > 1
      else
        first, last, high, low = 0, 63, 0, 0
      end

      h_max = components.max_of(&.horizontal)
      v_max = components.max_of(&.vertical)
      if scan.size == 1
        component = scan.first
        units_wide = (width * component.horizontal + 8 * h_max - 1) // (8 * h_max)
        units_high = (height * component.vertical + 8 * v_max - 1) // (8 * v_max)
      else
        units_wide = (width + 8 * h_max - 1) // (8 * h_max)
        units_high = (height + 8 * v_max - 1) // (8 * v_max)
      end

      decoder = ArithmeticDecoder.new(bytes, position)
      dc_contexts = Array(Bytes).new(4) { Bytes.new(64) }
      ac_contexts = Array(Bytes).new(4) { Bytes.new(256) }
      even = Bytes[113]
      # Each component's DC context: what its last difference was like.
      dc_context = Array(Int32).new(scan.size, 0)

      unit = 0
      units_high.times do |unit_y|
        units_wide.times do |unit_x|
          if restart_interval > 0 && unit > 0 && unit % restart_interval == 0
            decoder.restart
            dc_contexts.each(&.fill(0_u8))
            ac_contexts.each(&.fill(0_u8))
            scan.each(&.predictor = 0)
            dc_context.fill(0)
          end
          unit += 1

          scan.each_with_index do |component, slot|
            across = scan.size == 1 ? 1 : component.horizontal
            down = scan.size == 1 ? 1 : component.vertical
            down.times do |block_y|
              across.times do |block_x|
                index = ((unit_y * down + block_y) * component.blocks_wide + unit_x * across + block_x) * 64
                next if index + 64 > component.coefficients.size
                block = component.coefficients.to_unsafe + index
                if first == 0
                  if high == 0
                    dc_context[slot] = arithmetic_dc(decoder, dc_contexts[component.dc_table], dc_context[slot],
                      component, conditioning.dc_low[component.dc_table], conditioning.dc_high[component.dc_table])
                    block[0] = coefficient(component.predictor.to_u16!.to_i16!.to_i << low)
                  elsif decoder.decision(even, 0) == 1
                    block[0] = coefficient(block[0].to_i | (1 << low))
                  end
                end
                # A sequential scan sends each block's AC coefficients right after its DC one.
                band_first = progressive ? first : 1
                next if band_first == 0
                contexts = ac_contexts[component.ac_table]
                split = conditioning.ac_split[component.ac_table]
                if high == 0
                  arithmetic_ac_first(decoder, contexts, even, block, band_first, last, low, split)
                else
                  arithmetic_ac_refine(decoder, contexts, even, block, band_first, last, low)
                end
              end
            end
          end
        end
      end
      decoder.position
    end

    # One DC difference (T.81 F.2.4.1), added to the component's
    # prediction. Returns the context for its next difference.
    private def self.arithmetic_dc(decoder : ArithmeticDecoder, contexts : Bytes, context : Int32,
                                   component : Component, low : Int32, high : Int32) : Int32
      return 0 if decoder.decision(contexts, context) == 0
      sign = decoder.decision(contexts, context + 1)
      bin = context + 2 + sign
      magnitude = decoder.decision(contexts, bin)
      if magnitude != 0
        bin = 20
        while decoder.decision(contexts, bin) == 1
          magnitude <<= 1
          raise ImageError.new("JPEG arithmetic-coded DC difference is too large") if magnitude == 0x8000
          bin += 1
        end
      end
      next_context = if magnitude < (1 << low) >> 1
                       0
                     elsif magnitude > (1 << high) >> 1
                       12 + sign * 4
                     else
                       4 + sign * 4
                     end
      value = arithmetic_bits(decoder, contexts, bin + 14, magnitude)
      component.predictor = (component.predictor + (sign == 1 ? -value : value)) & 0xFFFF
      next_context
    end

    # The low bits of a magnitude whose top bit is `magnitude`, plus one.
    private def self.arithmetic_bits(decoder : ArithmeticDecoder, contexts : Bytes, bin : Int32, magnitude : Int32) : Int32
      value = magnitude
      bit = magnitude
      while (bit >>= 1) != 0
        value |= bit if decoder.decision(contexts, bin) == 1
      end
      value + 1
    end

    # The first bits of an AC band (T.81 F.2.4.2, G.2.3).
    private def self.arithmetic_ac_first(decoder : ArithmeticDecoder, contexts : Bytes, even : Bytes,
                                         block : Pointer(Int16), first : Int32, last : Int32, low : Int32,
                                         split : Int32) : Nil
      index = first
      while index <= last
        bin = 3 * (index - 1)
        break if decoder.decision(contexts, bin) == 1 # end of band
        while decoder.decision(contexts, bin + 1) == 0
          bin += 3
          index += 1
          raise ImageError.new("JPEG block has more than 64 coefficients") if index > last
        end
        sign = decoder.decision(even, 0)
        bin += 2
        magnitude = decoder.decision(contexts, bin)
        if magnitude != 0 && decoder.decision(contexts, bin) == 1
          magnitude <<= 1
          bin = index <= split ? 189 : 217
          while decoder.decision(contexts, bin) == 1
            magnitude <<= 1
            raise ImageError.new("JPEG arithmetic-coded coefficient is too large") if magnitude == 0x8000
            bin += 1
          end
        end
        value = arithmetic_bits(decoder, contexts, bin + 14, magnitude)
        block[ZIGZAG[index]] = coefficient((sign == 1 ? -value : value) << low)
        index += 1
      end
    end

    # One more bit of an AC band (T.81 G.2.3.2): a correction for each
    # coefficient already nonzero, and +-1 at this bit for new ones.
    private def self.arithmetic_ac_refine(decoder : ArithmeticDecoder, contexts : Bytes, even : Bytes,
                                          block : Pointer(Int16), first : Int32, last : Int32, low : Int32) : Nil
      plus = 1 << low
      minus = -1 << low
      # Where the band ended before this scan.
      ended = last
      while ended > 0 && block[ZIGZAG[ended]] == 0
        ended -= 1
      end

      index = first
      while index <= last
        bin = 3 * (index - 1)
        break if index > ended && decoder.decision(contexts, bin) == 1 # end of band
        loop do
          target = block + ZIGZAG[index]
          if target.value != 0
            if decoder.decision(contexts, bin + 2) == 1
              target.value = coefficient(target.value.to_i + (target.value < 0 ? minus : plus))
            end
            break
          end
          if decoder.decision(contexts, bin + 1) == 1
            target.value = coefficient(decoder.decision(even, 0) == 1 ? minus : plus)
            break
          end
          bin += 3
          index += 1
          raise ImageError.new("JPEG block has more than 64 coefficients") if index > last
        end
        index += 1
      end
    end

    private def self.coefficient(value : Int32) : Int16
      value.clamp(Int16::MIN.to_i, Int16::MAX.to_i).to_i16
    end

    # The first bits of an AC band: runs of zeros and new nonzero values.
    # Returns the end-of-band run left for the blocks that follow.
    private def self.first_ac_pass(reader : BitReader, table : HuffmanTable, block : Pointer(Int16),
                                   first : Int32, last : Int32, low : Int32, run : Int32) : Int32
      return run - 1 if run > 0

      index = first
      while index <= last
        symbol = table.decode(reader)
        zeros = symbol >> 4
        size = symbol & 15
        if size == 0
          if zeros < 15
            # This block's band ends here, and so do the next few blocks'.
            run = (1 << zeros) - 1
            run += reader.unsigned(zeros) if zeros > 0
            break
          end
          index += 16
          next
        end
        index += zeros
        raise ImageError.new("JPEG block has more than 64 coefficients") if index > last
        block[ZIGZAG[index]] = coefficient(reader.signed(size) << low)
        index += 1
      end
      run
    end

    # One more bit for an AC band. Coefficients that are already nonzero get
    # a correction bit as they are passed; a zero one may become +-1 at
    # this bit position.
    private def self.refine_ac_pass(reader : BitReader, table : HuffmanTable, block : Pointer(Int16),
                                    first : Int32, last : Int32, low : Int32, run : Int32) : Int32
      plus = 1 << low
      minus = -1 << low
      index = first

      if run == 0
        while index <= last
          symbol = table.decode(reader)
          zeros = symbol >> 4
          size = symbol & 15
          value = 0
          if size != 0
            raise ImageError.new("JPEG refinement scan has a coefficient larger than one bit") unless size == 1
            value = reader.bit == 1 ? plus : minus
          elsif zeros != 15
            run = 1 << zeros
            run += reader.unsigned(zeros) if zeros > 0
            break
          end

          # Pass `zeros` coefficients that are still zero, correcting the
          # nonzero ones on the way, and stop at the next zero one.
          while index <= last
            position = ZIGZAG[index]
            if block[position] != 0
              refine(reader, block + position, plus, minus)
            else
              zeros -= 1
              break if zeros < 0
            end
            index += 1
          end

          block[ZIGZAG[index]] = coefficient(value) if value != 0 && index <= last
          index += 1
        end
      end

      if run > 0
        # The rest of this band holds no new values, only corrections.
        while index <= last
          position = ZIGZAG[index]
          refine(reader, block + position, plus, minus) if block[position] != 0
          index += 1
        end
        run -= 1
      end
      run
    end

    private def self.refine(reader : BitReader, target : Pointer(Int16), plus : Int32, minus : Int32) : Nil
      return unless reader.bit == 1
      current = target.value.to_i
      return unless current & plus == 0
      target.value = coefficient(current >= 0 ? current + plus : current + minus)
    end

    # Progressive files: dequantize every block and turn it into samples.
    private def self.reconstruct(components : Array(Component), quantization : Hash(Int32, Array(Int32))) : Nil
      coefficients = StaticArray(Int32, 64).new(0)
      workspace = StaticArray(Float64, 64).new(0.0)
      components.each do |component|
        table = quantization[component.quantization]? ||
                raise ImageError.new("JPEG component uses a quantization table that was not defined")
        # The table is stored in zigzag order; the coefficients are not.
        natural = StaticArray(Int32, 64).new(0)
        64.times { |i| natural[ZIGZAG[i]] = table[i] }

        blocks_high = component.plane_height // 8
        blocks_high.times do |block_y|
          component.blocks_wide.times do |block_x|
            source = component.coefficients.to_unsafe + (block_y * component.blocks_wide + block_x) * 64
            64.times { |i| coefficients[i] = source[i].to_i * natural[i] }
            inverse_dct(pointerof(coefficients), pointerof(workspace), component, block_x * 8, block_y * 8)
          end
        end
      end
    end

    # Rows, then columns, then store the block at (x, y) of the plane.
    private def self.inverse_dct(coefficients : Pointer(StaticArray(Int32, 64)), workspace : Pointer(StaticArray(Float64, 64)),
                                 component : Component, x : Int32, y : Int32) : Nil
      block = coefficients.value.to_unsafe
      rows = workspace.value.to_unsafe
      basis = IDCT_BASIS.to_unsafe

      8.times do |v|
        8.times do |px|
          sum = 0.0
          8.times { |u| sum += basis[px * 8 + u] * block[v * 8 + u] }
          rows[v * 8 + px] = sum
        end
      end

      return if y + 8 > component.plane_height || x + 8 > component.plane_width
      plane = component.plane.to_unsafe
      # Samples are centred on zero; 12-bit ones are brought to 8 bits.
      top = (1 << component.precision) - 1
      center = (1 << (component.precision - 1)).to_f
      8.times do |py|
        8.times do |px|
          sum = 0.0
          8.times { |v| sum += basis[py * 8 + v] * rows[v * 8 + px] }
          value = (sum + center).round.clamp(0.0, top.to_f).to_i
          plane[(y + py) * component.plane_width + x + px] = (component.precision == 8 ? value : (value * 255 + top // 2) // top).to_u8
        end
      end
    end

    # Bring every component to full resolution and convert to gray or RGB.
    private def self.assemble(components : Array(Component), width : Int32, height : Int32,
                              adobe_transform : Int32?, adobe : Bool) : Image
      if components.size == 1
        component = components.first
        image = Image.new(width, height, 1)
        height.times do |y|
          image.data[y * width, width].copy_from(component.plane[y * component.plane_width, width])
        end
        return image
      end

      h_max = components.max_of(&.horizontal)
      v_max = components.max_of(&.vertical)
      # Three components are YCbCr unless Adobe's marker or the component
      # names say they are stored as RGB.
      stored_rgb = adobe_transform == 0 || components.map(&.id) == [82, 71, 66]
      # Four components are cyan, magenta, yellow and black. Adobe's
      # transform 2 stores the first three as YCbCr (YCCK), and files with
      # Adobe's marker store ink inverted: 255 is no ink.
      four = components.size == 4
      ycck = four && adobe_transform == 2
      image = Image.new(width, height, 3)
      sample = StaticArray(Int32, 4).new(0)
      height.times do |y|
        width.times do |x|
          components.each_with_index do |component, i|
            source_x = x * component.horizontal // h_max
            source_y = y * component.vertical // v_max
            sample[i] = component.plane[source_y * component.plane_width + source_x].to_i
          end
          target = (y * width + x) * 3
          if four
            if ycck
              luma = sample[0].to_f
              blue = sample[1] - 128.0
              red = sample[2] - 128.0
              # The three decode as for a colour picture, and the ink value
              # is that turned over.
              sample[0] = 255 - (luma + 1.402 * red).round.clamp(0.0, 255.0).to_i
              sample[1] = 255 - (luma - 0.344136 * blue - 0.714136 * red).round.clamp(0.0, 255.0).to_i
              sample[2] = 255 - (luma + 1.772 * blue).round.clamp(0.0, 255.0).to_i
            end
            # As light let through: each ink's share times black's.
            black = adobe ? sample[3] : 255 - sample[3]
            3.times do |i|
              light = adobe ? sample[i] : 255 - sample[i]
              image.data[target + i] = ((light * black + 127) // 255).to_u8
            end
          elsif stored_rgb
            3.times { |i| image.data[target + i] = sample[i].to_u8 }
          else
            luma = sample[0].to_f
            blue = sample[1] - 128.0
            red = sample[2] - 128.0
            image.data[target] = (luma + 1.402 * red).round.clamp(0.0, 255.0).to_u8
            image.data[target + 1] = (luma - 0.344136 * blue - 0.714136 * red).round.clamp(0.0, 255.0).to_u8
            image.data[target + 2] = (luma + 1.772 * blue).round.clamp(0.0, 255.0).to_u8
          end
        end
      end
      image
    end
  end
end
