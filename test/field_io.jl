using Constructs
using Test

@testset "Hidden fields become visible after successful I/O" begin
    @construct struct SelfReferencingMarker
        [marker]::Validator(UInt8, v -> v === this.marker)
    end

    io = IOBuffer()
    @test_throws ValidationError serialize(io, SelfReferencingMarker())
    @test isempty(take!(io))
    @test_throws ValidationError deserialize(SelfReferencingMarker, [0x00])

    @construct struct RepeatedMarker
        [marker]::Validator(UInt8, v -> this.marker isa UndefProperty && v <= 0x01)
        echo::Validator(UInt8, v -> v === this.marker)
    end

    @test serialize(RepeatedMarker(0x00)) == [0x00, 0x00]
    @test_throws ValidationError serialize(RepeatedMarker(0x01))
    @test deserialize(RepeatedMarker, [0x01, 0x01]) === RepeatedMarker(0x01)
    @test_throws ValidationError deserialize(RepeatedMarker, [0x01, 0x00])
end

@testset "Hidden fields with UndefProperty defaults" begin
    @construct struct HiddenPlaceholder
        [marker]::Optional(Const(0x01), UndefProperty{UInt8}())
        value::Validator(UInt8, v -> this.marker === UndefProperty{UInt8}())
        ::Try(Padded(Singleton(UndefProperty{UInt8}()), 1), UInt8)
    end

    packet = HiddenPlaceholder(0xab)
    @test @inferred(serialize(packet)) == [0xab, 0x00]
    @test deserialize(HiddenPlaceholder, [0xab, 0x00]) === packet
    @test_throws ValidationError deserialize(HiddenPlaceholder, [0x01, 0xab, 0x00])
end

@testset "Overwrite in dependent layouts" begin
    @construct struct OverwrittenTag
        tag::Overwrite(UInt8, 0x01)
        data::if this.tag == 1
            UInt16be
        else
            UInt16le
        end
    end

    packet = OverwrittenTag(0, 0x1234)
    bytes = serialize(packet)
    @test bytes == b"\x01\x12\x34"
    @test deserialize(OverwrittenTag, bytes) === OverwrittenTag(1, 0x1234)
    @test packet.tag === 0x00

    @construct struct DerivedLength
        count::Overwrite(UInt16be, _ -> length(this.data))
        data::SizedArray(UInt8, this.count)
    end
    @test serialize(DerivedLength(0, [0xaa, 0xbb])) == b"\x00\x02\xaa\xbb"

    @construct struct NestedOverwrite
        tag::Overwrite(Overwrite(UInt8, 0x02), 0x01)
        if this.tag == 2
            ::Const(0xff)
        end
    end
    @test serialize(NestedOverwrite(0)) == b"\x02\xff"
end

function counted_overwrite(value; calls, kw...)
    push!(calls, value)
    0x01
end

@testset "Overwrite getter runs once with context" begin
    @construct struct ConditionalOverwrite
        flag::UInt8
        if this.flag == 1
            tag::Overwrite(UInt8, counted_overwrite)
            [count]::Overwrite(UInt8, counted_overwrite)
            if this.tag == 1
                data::SizedArray(UInt8, this.count)
            end
        end
    end
    calls = Any[]
    packet = ConditionalOverwrite(1, 0x00, [0xff])
    @test serialize(packet; calls) == b"\x01\x01\x01\xff"
    @test calls == [0x00, UndefProperty{UInt8}()]
    empty!(calls)
    @test_throws ValidationError serialize(ConditionalOverwrite(1, nothing, [0xff]); calls)
    @test isempty(calls)
    @test serialize(ConditionalOverwrite(0, nothing, nothing); calls) == b"\x00"
    @test isempty(calls)
end

@testset "Encoded NUL terminator boundaries" begin
    for enc in ("UTF-8", "UTF-16LE", "UTF-16BE", "UTF-32LE", "GB18030", "UTF-7")
        c = NullTerminatedString(enc)
        seq = Sequence(c, UInt8)
        for str in ("", "AĀ啊", repeat("你好", 100))
            # The binary suffix need not be valid text in the selected encoding.
            io = IOBuffer()
            n = serialize(seq, io, (str, 0xff))
            @test n == position(io)
            bytes = take!(io)
            input = IOBuffer(bytes)
            @test deserialize(c, input) == str
            @test position(input) == length(bytes) - 1
            @test read(input) == [0xff]
            stream = Base.PipeBuffer()
            @test serialize(seq, stream, (str, 0xff)) == length(bytes)
            @test deserialize(seq, stream) == (str, 0xff)
            @test eof(stream)
        end
    end
    # Exercise the incremental path with a stateful encoding.
    c = NullTerminatedString("ISO-2022-JP")
    stream = Base.PipeBuffer()
    bytes = serialize(c, "あ")
    write(stream, bytes, bytes, 0xff)
    @test deserialize(c, stream) == "あ"
    @test deserialize(c, stream) == "あ"
    @test read(stream) == [0xff]

    # EOF without a NUL must still return the text decoded so far.
    @test deserialize(c, bytes[1:end-1]) == "あ"
end
