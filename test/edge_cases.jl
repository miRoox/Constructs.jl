using Constructs
using Test

@testset "PrefixedArray argument validation" begin
    @test_throws ArgumentError PrefixedArray(Float64, UInt8)
    @test_throws ArgumentError PrefixedArray(Sequence(UInt8, Float32), UInt8)
    @test_throws ArgumentError PrefixedArray(Vector{UInt8}, Float64, UInt8)
    @test_throws ArgumentError PrefixedArray(Matrix{UInt8}, UInt8, UInt8)
    @test_throws ArgumentError PrefixedArray(BitVector, UInt8, UInt8)
    @test_throws ArgumentError PrefixedArray(Vector{Int8}, Sequence(UInt8, UInt16), Int8)
    layout = PrefixedArray(BitMatrix, Sequence(UInt8, UInt16be), Bool)
    bits = BitMatrix([true false; true true])
    @test deserialize(layout, serialize(layout, bits)) == bits
end

struct IndexedSize <: Construct{UInt8} end
function Constructs.estimatesize(::IndexedSize; kw...)
    ExactSize(only(kw[Constructs.pathkw].segments))
end

@testset "One-member size estimates" begin
    @test estimatesize(Tuple{UInt16}) == ExactSize(2)
    @test estimatesize(Sequence(IndexedSize())) == ExactSize(1)
    for member in (UInt16be, Char, PrefixedString(UInt8))
        @test estimatesize(Sequence(member)) == estimatesize(member)
    end
end

@testset "GreedyVector paths and iteration limit" begin
    indexed(v; kw...) = xor(v, UInt8(last(kw[Constructs.pathkw].segments)::Int))
    layout = GreedyVector(Adapter(UInt8, indexed))
    values = [0x10, 0x10]
    bytes = serialize(layout, values)
    @test bytes == [0x11, 0x12]
    @test deserialize(layout, bytes; max_iter=2) == values
    io = IOBuffer(bytes)
    @test_throws ExceedMaxIterations deserialize(layout, io; max_iter=1)
    @test position(io) == 1
    io = IOBuffer(b"\x12\x34\xff")
    @test deserialize(GreedyVector(UInt16be), io) == [0x1234]
    @test read(io) == [0xff]
end

@testset "Complete string fields" begin
    for enc in ((), ("UTF-8",), ("UTF-16LE",), ("GB18030",))
        padded = PaddedString(4, enc...)
        prefixed = PrefixedString(UInt8, enc...)
        @test deserialize(padded, zeros(UInt8, 4)) == ""
        @test deserialize(PaddedString(0, enc...), UInt8[]) == ""
        @test deserialize(prefixed, [0x00]) == ""
        for layout in (padded, prefixed)
            for value in ("", "ab")
                bytes = serialize(layout, value)
                io = IOBuffer(vcat(bytes, 0xff))
                @test deserialize(layout, io) == value
                @test read(io) == [0xff]
                @test_throws EOFError deserialize(layout, bytes[1:end-1])
            end
        end
        @test_throws EOFError deserialize(padded, b"\0\0")
        @test_throws EOFError deserialize(prefixed, b"\x04a")
    end
    io = IOBuffer(b"\x04a")
    @test deserialize(Optional(PrefixedString(UInt8)), io) === nothing
    @test position(io) == 0
    @test deserialize(Try(PaddedString(4), UInt8), io) == 0x04
    @test position(io) == 1
end

@testset "Padded consumes all reserved bytes" begin
    @test deserialize(Padded(0), UInt8[]) === nothing
    @test_throws EOFError deserialize(Padded(1), UInt8[])
    @test_throws EOFError deserialize(Padded(UInt8, 3), [0x11, 0xff])
    @test deserialize(Padded(UInt8, 1), [0x11]) == 0x11
    @test_throws PaddedError deserialize(Padded(UInt16be, 1), [0x11, 0x22])
    io = IOBuffer(vcat(0x11, fill(0xff, 8193), 0x22))
    @test deserialize(Padded(UInt8, 8194), io) == 0x11
    @test read(io) == [0x22]
    @test_throws EOFError deserialize(Padded(8193), zeros(UInt8, 8192))
    @test_throws EOFError deserialize(Sequence(UInt8, Padded(typemax(UInt))), [0x11])
    mktemp() do _, file
        write(file, 0x11)
        seekstart(file)
        @test_throws EOFError deserialize(Padded(UInt8, 2), file)
    end
end

@testset "Overlapping serialization types" begin
    wide = Adapter(UInt16le, Integer)
    for layout in (Try(wide, UInt8), Optional(wide, 0xff))
        @test @inferred(serialize(layout, 0x01)) == [0x01, 0x00]
        io = IOBuffer()
        @test @inferred(serialize(layout, io, 0x01)) == 2
        @test take!(io) == [0x01, 0x00]
    end

    left = Adapter(UInt16le, Union{UInt8, UInt16})
    right = Adapter(UInt8, Union{UInt8, Int8})
    choice = Try(left, right)
    @test @inferred(serialize(choice, 0x01)) == [0x01, 0x00]
    @test serialize(choice, 0x0102) == [0x02, 0x01]
    @test serialize(choice, Int8(3)) == [0x03]

    # Only a declared subtype relationship makes the first write recoverable.
    @test serialize(Try(Const(0x02), wide), 0x01) == [0x01, 0x00]
    bad = Padded(wide, 1)
    for layout in (Try(bad, UInt8), Optional(bad, 0xff), Try(Padded(left, 1), right))
        io = IOBuffer()
        @test_throws PaddedError serialize(layout, io, 0x01)
        @test take!(io) == [0x01, 0x00]
    end
end

struct PartialOutput <: IO end
Base.write(::PartialOutput, bytes::Vector{UInt8}) = length(bytes) - 1

struct InvalidDefault <: Construct{UInt8} end
function Constructs.default(::InvalidDefault; calls, replacement, kw...)
    calls[] += 1
    calls[] == 1 || error("repeated default lookup")
    replacement
end

@testset "UndefProperty as data or placeholder" begin
    u = UndefProperty{UInt8}()
    optional = Optional(UInt8, u)
    io = IOBuffer()
    @test @inferred(serialize(optional, io, u)) === 0
    @test isempty(take!(io))
    @test isempty(@inferred serialize(optional, u))

    serializer = JuliaSerializer(typeof(u))
    for layout in (serializer, Try(serializer, UInt8), JuliaSerializer(), Try(JuliaSerializer(), Singleton(u)))
        @test @inferred(serialize(layout, io, u)) === nothing
        bytes = take!(io)
        @test @inferred(serialize(layout, u)) == bytes
        @test deserialize(layout, bytes) === u
    end
    @test @inferred(serialize(Try(UInt8, serializer), u)) == serialize(serializer, u)

    # An explicit common type can include placeholders outside both branches.
    @test @inferred(serialize(Optional{Any}(UInt8, 0xff), u)) == [0xff]
    @test @inferred(serialize(Try{Any}(Const(0x02), UInt16le), u)) == [0x02]
    @test isempty(@inferred serialize(optional, UndefProperty()))
    @test @inferred(serialize(Try(serializer, UInt8), UndefProperty())) == serialize(serializer, u)

    for replacement in (u, UndefProperty())
        calls = Ref(0)
        @test_throws MethodError serialize(InvalidDefault(), io, u; calls, replacement)
        @test calls[] == 1
        @test isempty(take!(io))
    end

    # The same branch priority and recovery rules apply to accepted placeholders.
    padded = Padded(Const(Singleton(u), u), 1)
    nested = Sequence(Optional(Try(padded, UInt8), u), UInt8)
    @test @inferred(serialize(nested, (u, 0xff))) == [0x00, 0xff]
    @test deserialize(nested, [0x00, 0xff]) === (u, 0xff)
    bad = Padded(padded, 0)
    @test serialize(Try(bad, padded), u) == [0x00]
    @test isempty(serialize(Optional(bad, u), u))
    @test_throws "short write" serialize(Try(padded, padded), PartialOutput(), u)

    wide = Padded(Optional(padded), 0)
    for layout in (Try(bad, UInt8), Try(wide, padded), Optional(wide, u))
        @test_throws PaddedError serialize(layout, io, u)
        @test take!(io) == [0x00]
    end
end

@testset "UndefProperty in widened nested choices" begin
    u = UndefProperty{UInt8}()
    choice = Try{Any}(Const(0x02), UInt16le, UInt32le)
    io = IOBuffer()
    @test @inferred(serialize(choice, io, u)) == 1
    @test take!(io) == [0x02]
    @test deserialize(choice, serialize(choice, u)) === 0x02
    calls = Ref(0)
    invalid = Try{Any}(InvalidDefault(), UInt16le, UInt32le)
    @test_throws MethodError serialize(invalid, io, u; calls, replacement=u)
    @test calls[] == 1
    @test isempty(take!(io))

    # An inner Any result alone cannot accept the placeholder as data.
    inner = Optional{Any}(UInt16le, 0x1111)
    @test @inferred(serialize(Try(Const(0x02), inner), u)) == [0x02]
    @test serialize(Optional(inner, 0x2222), u) == [0x22, 0x22]
    @test isempty(serialize(Optional(choice, u), u))
    @test isempty(serialize(Try(inner, Singleton(u)), u))
    accepted = Try{Any}(Const(0x02), UInt16le, Padded(Singleton(u), 3))
    @test @inferred(serialize(accepted, u)) == [0x00, 0x00, 0x00]

    # Widening still allows an ordinary value to recover in the tail.
    bad = Padded(Adapter(UInt16le, Integer), 1)
    @test serialize(Try{Any}(bad, UInt8, UInt16le), 0x01) == [0x01]
end

@testset "Speculative serialization" begin
    bad = Padded(UInt16le, 1) # writes both bytes before throwing
    small = Adapter(UInt8, UInt16)
    choice = Try(bad, small)
    optional = Optional(bad, 0x0000)
    @test serialize(choice, 0x0022) == [0x22]
    @test isempty(serialize(optional, 0x0022))
    @test serialize(Try(bad, bad, small), 0x0022) == [0x22]
    @test serialize(Optional(choice, 0x0000), 0x0022) == [0x22]
    @test serialize(Sequence(optional, UInt8), (0x0022, 0xff)) == [0xff]

    for (layout, n, expected) in ((choice, 1, b"p\x22yz"), (optional, 0, b"pxyz"))
        io = IOBuffer()
        write(io, b"pxyz")
        seek(io, 1)
        @test serialize(layout, io, 0x0022) == n
        @test position(io) == 1 + n
        @test take!(io) == expected
    end
    io = IOBuffer()
    @test_throws PaddedError serialize(Try(bad, bad), io, 0x1234)
    @test take!(io) == [0x34, 0x12] # final branch still writes directly

    for layout in (Try(UInt16be, small), Optional(UInt16be, 0x0000))
        stream = Base.PipeBuffer()
        @test serialize(layout, stream, 0x0022) == 2
        @test read(stream) == [0x00, 0x22]
        @test_throws "short write" serialize(layout, PartialOutput(), 0x0022)
        @test_throws ArgumentError serialize(layout, IOBuffer(b""), 0x0022)
    end
    mask = Adapter(UInt8, (v; mask, kw...) -> xor(v, mask))
    @test serialize(Try(mask, UInt8), 0x11; mask=0xff) == [0xee]
end
