using Constructs
using Test

@testset "conditional field layout" begin
    @construct struct TaggedValue
        tag::Int8
        value::if this.tag > 0
            Int
        else
            UInt
        end
    end

    @test fieldnames(TaggedValue) == (:tag, :value)
    @test fieldtypes(TaggedValue) == (Int8, Union{Int, UInt})
    @test estimatesize(TaggedValue) == ExactSize(1 + sizeof(Int))
    for (tag, value) in ((Int8(1), -3), (Int8(-1), UInt(3)))
        bytes = vcat(serialize(tag), serialize(value))
        io = IOBuffer()
        @test serialize(io, TaggedValue(tag, value)) == length(bytes)
        @test take!(io) == bytes
        decoded = deserialize(TaggedValue, bytes)
        @test decoded.tag === tag
        @test decoded.value === value
    end
    io = IOBuffer()
    outer = Constructs.with_property((;), :outer)
    caught = try
        serialize(io, TaggedValue(1, UInt(3)); outer...)
    catch ex
        ex
    end
    @test caught isa ValidationError
    @test occursin("(this) -> :outer -> :value expects $Int, got $UInt", sprint(showerror, caught))
    @test take!(io) == [0x01]
    @test_throws EOFError deserialize(TaggedValue, [0x01])
end

@testset "conditional field groups" begin
    @construct struct TaggedFields
        tag::Int8
        if this.tag > 0
            value1::Int
        else
            value2::UInt
        end
    end

    @test fieldnames(TaggedFields) == (:tag, :value1, :value2)
    @test fieldtypes(TaggedFields) == (Int8, Union{Nothing, Int}, Union{Nothing, UInt})
    @test estimatesize(TaggedFields) == ExactSize(1 + sizeof(Int))
    for tag in (Int8(1), Int8(0))
        obj = TaggedFields(tag, 3, UInt(9))
        bytes = vcat(serialize(tag), serialize(tag > 0 ? obj.value1 : obj.value2))
        io = IOBuffer()
        @test serialize(io, obj) == length(bytes)
        @test take!(io) == bytes
        decoded = deserialize(TaggedFields, bytes)
        @test decoded.value1 === (tag > 0 ? 3 : nothing)
        @test decoded.value2 === (tag > 0 ? nothing : UInt(9))
        @test obj.value1 === 3 && obj.value2 === UInt(9)
    end
    @test_throws ValidationError serialize(TaggedFields(1, nothing, UInt(9)))

    @construct struct OptionalPayload
        tag::UInt8
        if this.tag == 1
            group::UInt8
        end
        value::if !isnothing(this.group)
            UInt16be
        end
        tail::if isnothing(this.value)
            UInt16le
        else
            UInt16be
        end
    end
    @test fieldtypes(OptionalPayload) ==
        (UInt8, Union{Nothing, UInt8}, Union{Nothing, UInt16}, UInt16)
    @test estimatesize(OptionalPayload) == RangedSize(3, 6)
    present = OptionalPayload(1, 0x02, 0x1234, 0xabcd)
    absent = OptionalPayload(0, 0x02, 0x1234, 0xabcd)
    @test serialize(present) == b"\x01\x02\x12\x34\xab\xcd"
    @test serialize(absent) == b"\x00\xcd\xab"
    @test absent.group === 0x02 && absent.value === 0x1234
    io = IOBuffer(vcat(serialize(absent), serialize(present)))
    decoded = deserialize(OptionalPayload, io)
    @test decoded.group === nothing && decoded.value === nothing && decoded.tail === 0xabcd
    @test position(io) == 3
    @test deserialize(OptionalPayload, io) === present
    @test eof(io)
    @test_throws ValidationError serialize(OptionalPayload(1, 0x02, nothing, 0xabcd))
end

@testset "shared fields in nested branches" begin
    @construct struct SwappedFields
        tag::UInt8
        if this.tag == 1
            first::UInt8
            second::UInt16be
        else
            second::UInt8
            first::UInt16le
        end
    end
    @test fieldnames(SwappedFields) == (:tag, :first, :second)
    @test fieldtypes(SwappedFields) == (UInt8, Union{UInt8, UInt16}, Union{UInt8, UInt16})
    @test estimatesize(SwappedFields) == ExactSize(4)
    for (obj, bytes) in ((SwappedFields(1, 0xaa, 0x1234), b"\x01\xaa\x12\x34"),
                         (SwappedFields(0, 0x1234, 0xaa), b"\x00\xaa\x34\x12"))
        @test serialize(obj) == bytes
        @test deserialize(SwappedFields, bytes) === obj
    end

    @construct struct OrderedVariants
        tag::Int8
        if this.tag > 0
            value::UInt16be
            marker::UInt8
        elseif this.tag == 0
            marker::UInt8
            value::Int16le
        else
            if this.tag == -1
                value::Int8
            end
        end
    end

    @test fieldnames(OrderedVariants) == (:tag, :value, :marker)
    @test fieldtype(OrderedVariants, :value) == Union{Nothing, UInt16, Int16, Int8}
    @test fieldtype(OrderedVariants, :marker) == Union{Nothing, UInt8}
    @test estimatesize(OrderedVariants) == RangedSize(1, 4)
    for (obj, bytes) in (
        (OrderedVariants(1, 0x1234, 0xaa), b"\x01\x12\x34\xaa"),
        (OrderedVariants(0, Int16(0x1234), 0xaa), b"\x00\xaa\x34\x12"),
        (OrderedVariants(-1, Int8(-2), nothing), b"\xff\xfe"),
        (OrderedVariants(-2, nothing, nothing), b"\xfe"),
    )
        @test serialize(obj) == bytes
        @test deserialize(OrderedVariants, bytes) === obj
    end
    @test_throws ValidationError serialize(OrderedVariants(1, Int16(3), 0xaa))

    for ex in (
        :(@construct struct Bad
            if true
                x::UInt8
                x::Int8
            end
        end),
        :(@construct struct Bad
            if true
                x::UInt8
            end
            x::UInt16
        end),
    )
        @test_throws "duplicate field on the same layout path: x" macroexpand(@__MODULE__, ex)
    end
end

const condition_calls = Ref(0)
const layout_calls = Ref(0)
function counted_condition(tag)
    condition_calls[] += 1
    tag > 0
end
function counted_prefix(tag)
    layout_calls[] += 1
    Const(tag)
end

@testset "conditional hidden layouts and single evaluation" begin
    @construct struct LocalLayout
        tag::Int8
        value::if this.tag >= 0
            prefix = counted_prefix(this.tag)
            if this.tag > 0
                prefix
            else
                UInt8
            end
        end
    end
    @test fieldtype(LocalLayout, :value) == Union{Int8, UInt8, Nothing}
    layout_calls[] = 0
    @test serialize(LocalLayout(1, Int8(1))) == b"\x01\x01"
    @test layout_calls[] == 1
    @test deserialize(LocalLayout, b"\x00\x03").value === 0x03
    @test layout_calls[] == 2
    @test estimatesize(LocalLayout) isa ConstructSize

    @construct struct HiddenVariants
        tag::Int8
        [prefix]::if counted_condition(this.tag)
            counted_prefix(this.tag)
        elseif this.tag == 0
            if this.tag >= 0
                Const(Int8(7))
            end
        end
        if !isnothing(this.prefix)
            ::Const(0xaa)
        end
    end

    @test fieldnames(HiddenVariants) == (:tag,)
    @test fieldtype(typeof(Container{HiddenVariants}()), :prefix) ==
        Union{Int8, Nothing, UndefProperty{Union{Int8, Nothing}}}
    for (tag, bytes) in ((1, b"\x01\x01\xaa"), (0, b"\x00\x07\xaa"), (-1, b"\xff"))
        condition_calls[] = layout_calls[] = 0
        @test serialize(HiddenVariants(tag)) == bytes
        @test condition_calls[] == 1
        @test layout_calls[] == (tag > 0)
        @test deserialize(HiddenVariants, bytes).tag == tag
        @test condition_calls[] == 2
        @test layout_calls[] == 2 * (tag > 0)
    end
    condition_calls[] = 0
    estimatesize(HiddenVariants)
    @test condition_calls[] == 0
end

struct BrokenSize <: Construct{UInt8} end
Constructs.estimatesize(::BrokenSize; contextkw...) = length(0x01, 0x02)

@testset "estimates with unknown layout inputs" begin
    @construct struct OptionalPadding
        tag::UInt8
        if this.tag == 0x01
            x::UInt8
        end
        ::Padded(isnothing(this.x) ? 8 : 1)
    end
    bound = estimatesize(OptionalPadding)
    for (record, nbytes) in ((OptionalPadding(0, nothing), 9), (OptionalPadding(1, 0x02), 3))
        @test length(serialize(record)) == nbytes
        @test nbytes in bound
    end

    @construct struct GuardedConstant
        tag::UInt8
        value::if this.tag === 0x01
            Const(this.tag::UInt8)
        else
            Const(0x00)
        end
    end
    for tag in (0x00, 0x01)
        record = GuardedConstant(tag, tag)
        @test serialize(record) == [tag, tag]
        @test deserialize(GuardedConstant, [tag, tag]) === record
    end
    @test 2 in estimatesize(GuardedConstant)

    @construct struct BrokenSizeArm
        tag::UInt8
        value::if this.tag == 0x01
            BrokenSize()
        else
            UInt8
        end
    end
    @test_throws MethodError estimatesize(BrokenSizeArm)
end

@testset "explicitly rejected field layout" begin
    @construct struct RejectTag
        tag::UInt8
        value::if this.tag == 0x01
            Const(0x01)
        else
            throw(ValidationError("unsupported tag"))
        end
    end
    @test fieldtype(RejectTag, :value) === UInt8
    @test estimatesize(RejectTag) == ExactSize(2)
    @test serialize(RejectTag(1, 1)) == [0x01, 0x01]
    @test deserialize(RejectTag, [0x01, 0x01]) === RejectTag(1, 1)
    io = IOBuffer()
    @test_throws ValidationError serialize(io, RejectTag(2, 1))
    @test take!(io) == [0x02]
    io = IOBuffer([0x02, 0x01])
    @test_throws ValidationError deserialize(RejectTag, io)
    @test position(io) == 1

    @construct struct RejectGroup
        tag::UInt8
        if this.tag == 0x00
            ::Padded(4)
            value::error("unsupported tag")
            ::Padded(8)
        else
            value::UInt16be
        end
    end
    @test fieldtype(RejectGroup, :value) === UInt16
    @test estimatesize(RejectGroup) == ExactSize(3)
    io = IOBuffer()
    @test_throws "unsupported tag" serialize(io, RejectGroup(0, 0x1234))
    @test position(io) == 5
end

@testset "Only returning arms contribute record types" begin
    @construct struct RejectMissing
        tag::UInt8
        if this.tag == 1
            value::UInt16be
        else
            ::throw(ValidationError("missing value"))
        end
    end
    @test fieldtypes(RejectMissing) == (UInt8, UInt16)
    @test estimatesize(RejectMissing) == ExactSize(3)
    @test deserialize(RejectMissing, b"\x01\x12\x34") === RejectMissing(1, 0x1234)
    @test_throws ValidationError deserialize(RejectMissing, [0x00])
    @test_throws ValidationError serialize(RejectMissing(0, 0x1234))

    @construct struct RejectIntermediate
        tag::UInt8
        if this.tag == 1
            value::UInt8
        elseif this.tag == 2
            [value]::Const(UInt16be, 0xabcd)
            ::error("rejected $(this.value)")
        else
            ::RaiseError("unsupported tag")
        end
    end
    @test fieldtype(RejectIntermediate, :value) === UInt8
    @test estimatesize(RejectIntermediate) == ExactSize(2)
    @test serialize(RejectIntermediate(1, 0x07)) == [0x01, 0x07]
    io = IOBuffer()
    @test_throws "rejected 43981" serialize(io, RejectIntermediate(2, 0x07))
    @test take!(io) == b"\x02\xab\xcd"
    io = IOBuffer(b"\x02\xab\xcd\xff")
    @test_throws "rejected 43981" deserialize(RejectIntermediate, io)
    @test read(io) == [0xff]
    @test_throws "unsupported tag" serialize(RejectIntermediate(3, 0x07))

    @construct struct RejectOrOmit
        tag::UInt8
        if this.tag != 0
            value::if this.tag == 1
                UInt8
            else
                RaiseError("unsupported value")
            end
        end
    end
    @test fieldtype(RejectOrOmit, :value) == Union{Nothing, UInt8}
    @test deserialize(RejectOrOmit, [0x00]).value === nothing
    @test_throws "unsupported value" serialize(RejectOrOmit(2, 0x01))
    @test_throws "unsupported value" deserialize(RejectOrOmit, [0x02])
end
