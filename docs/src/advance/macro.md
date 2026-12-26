```@meta
CurrentModule = Constructs
DocTestSetup = :(using Constructs)
```

# The `@construct` Macro

[`@construct`](@ref) defines both a Julia record type and its binary layout.
Field annotations may be types or construct expressions. The macro infers each
field's Julia value type from its construct, so `value::UInt16le` becomes a real
`value::UInt16` field.

## Named records and dependent fields

Fields are processed in declaration order. During deserialization, [`this`](@ref)
provides access to fields already read. During serialization, it starts with
the stored fields of the supplied object.

```jldoctest macro_fields
julia> @construct PacketLayout struct Packet
           ::Const(b"PK")
           count::UInt8
           payload::SizedArray(UInt16be, this.count)
       end

julia> fieldnames(Packet)
(:count, :payload)

julia> fieldtype(Packet, :payload) == Vector{UInt16}
true

julia> Construct(Packet) isa PacketLayout
true

julia> packet = deserialize(Packet, b"PK\x02\x00\x01\x00\x02");

julia> packet.payload == UInt16[1, 2]
true

julia> serialize(Packet(2, UInt16[1, 2])) == b"PK\x02\x00\x01\x00\x02"
true
```

`PacketLayout` is an optional name for the generated construct type. If omitted,
the macro chooses an internal name; `Construct(Packet)` still retrieves an
instance. Use `PacketLayout()` when passing the named layout explicitly.

An ordinary stored length field is not recomputed on serialization. In this
example the payload must have the shape specified by `count`, otherwise
`SizedArray` raises `DimensionMismatch`.

## Conditional layouts

Use `if` after `::` to choose the layout of one field. Reading and writing
evaluate each condition once when it is reached and use the selected branch.
Each branch can return a type or a construct. The field's Julia type is the
union of their value types.
For example, these two layouts both store a `UInt16` and use different byte orders.

```jldoctest
julia> @construct struct TaggedWord
           tag::Int8
           value::if this.tag > 0
               UInt16be
           else
               UInt16le
           end
       end

julia> fieldtype(TaggedWord, :value) == UInt16
true

julia> serialize(TaggedWord(1, 0x1234)) == b"\x01\x12\x34"
true

julia> deserialize(TaggedWord, b"\x00\x34\x12").value === 0x1234
true
```

Writing checks the value against the selected layout before writing that field.
For example, if the alternatives are `Int` and `UInt`, supplying `UInt(3)` when
the tag selects `Int` raises a [`ValidationError`](@ref). Earlier fields have
already been written to the stream.

Use `if` between fields to select a group. Each branch reads or writes its
fields in declaration order. A field absent from the selected branch consumes
zero bytes and becomes `nothing` in `this` for subsequent fields. During
serialization this happens in the temporary container, so the caller's object
keeps its original values.

```jldoctest
julia> @construct struct TaggedFields
           tag::Int8
           if this.tag > 0
               word::UInt16be
           else
               byte::UInt8
           end
       end

julia> fieldtypes(TaggedFields) == (Int8, Union{Nothing,UInt16}, Union{Nothing,UInt8})
true

julia> serialize(TaggedFields(1, 0x1234, 0xff)) == b"\x01\x12\x34"
true

julia> decoded = deserialize(TaggedFields, b"\x00\xff");

julia> decoded.word === nothing && decoded.byte === 0xff
true

julia> estimatesize(TaggedFields) == RangedSize(2, 3)
true
```

Both forms support `elseif`, nesting and an omitted `else`. For example,
`value::if this.tag > 0; UInt16be; end` creates a `Union{Nothing,UInt16}` field.
A false condition skips the value even when the caller supplies one. The record
constructor still takes an argument for that field.

Mutually exclusive declarations with the same name share one field, positioned
at its first appearance in the record. Its type includes `Nothing` if any returning path
omits it. Declaring the same name twice on one path raises an error during macro
expansion. Each branch retains its own wire order. Size estimation sums the
fields within each branch and takes the union of those estimates, counting an
omitted branch as zero bytes. A field layout can explicitly reject a tag with
`throw(ValidationError("unsupported tag"))`. Reading or writing that tag raises
the error. A branch that always throws contributes `Union{}` to every field
type and is excluded from the size estimate. For example, if one branch reads
`x::UInt8` and the other throws, the record stores `x::UInt8`. Fields before
the throw are still processed in wire order, even on the rejected path.

## Hidden fields and derived lengths

There are three field forms:

| Declaration | Stored in the Julia record? | Available by name through `this`? |
|:------------|:----------------------------|:----------------------------------|
| `name::layout` | Yes | Yes |
| `[name]::layout` | No | Yes |
| `::layout` | No | No user-chosen name |

Hidden and anonymous fields are still read and written. On serialization the
macro obtains their values through [`Constructs.default`](@ref). `Const` and
`Padded` are common anonymous fields.

A hidden field becomes available through `this` only after its read or write
succeeds. During validation of `[marker]`, `this.marker` is still an
[`UndefProperty`](@ref), even when a default has already been computed.
Use the validator argument to check the current value, for example
`[marker]::Validator(UInt8, v -> v <= 0x01)`. A later field can then use
`Validator(UInt8, v -> v === this.marker)` to check that it repeats the marker.

To calculate a hidden length from the payload, use [`Overwrite`](@ref):

```jldoctest
julia> @construct struct Message
           ::Const(b"M")
           [count]::Overwrite(UInt8, _ -> length(this.payload))
           payload::SizedArray(UInt8, this.count)
       end

julia> fieldnames(Message)
(:payload,)

julia> serialize(Message(UInt8[10, 20, 30])) == b"M\x03\x0a\x14\x1e"
true

julia> deserialize(Message, b"M\x02\x0a\x14").payload == UInt8[10, 20]
true
```

While reading, `count` comes from the input and is available before `payload`.
While writing, the getter can see the stored payload before it is written.
After the write succeeds, the array layout sees the computed length in `this.count`.
The getter ignores its argument because default lookup for a hidden field
passes an [`UndefProperty`](@ref). A hidden field without
an appropriate default can parse successfully but fail to serialize.

For both visible and hidden `Overwrite` fields, the getter runs once per write.
If a stored tag of 0 is overwritten with 1, a subsequent `if this.tag == 1`
takes the true branch. The caller's record keeps its original tag.

## Expand `@construct`

Use Julia's `@macroexpand` to inspect the generated definitions:

```julia
@macroexpand @construct SampleLayout struct Sample
    tag::UInt8
    value::UInt16be
end
```

The expansion contains the following pieces (internal names are generated):

1. The record type, containing the inferred types of visible fields.
2. A subtype of `Construct{Sample}` and a `Construct(::Type{Sample})` method.
3. An intermediate container type and `Container{Sample}()` constructor.
4. Stream methods for `serialize` and `deserialize`, plus `estimatesize`.

Serialization creates `Container(value)`, writes each field in order, and sums
the byte counts. Deserialization starts from an empty container, assigns each
decoded field, and calls the record constructor with the visible fields in
declaration order. Keep a constructor accepting those values if adding custom
inner constructors.

## Containers and undefined properties

[`Container{T}`](@ref Container) is the intermediate representation used while
a record is being processed. It can hold both visible and hidden fields.
`Container(obj)` copies an object's stored properties, whereas `Container{T}()`
starts with undefined properties represented by `UndefProperty{FieldType}()`.

```jldoctest macro_fields
julia> pending = Container{Packet}();

julia> pending.count isa UndefProperty{UInt8}
true

julia> ready = Container(Packet(2, UInt16[1, 2]));

julia> ready.count == 2
true
```

An uninitialized property cannot supply a field value. For example, a length
expression cannot use a later field that has not yet been read. A layout can
also explicitly accept `UndefProperty` as data, as described in
[Size estimates and defaults](@ref). Containers are
intended for inspection and generated processing; direct assignment through
`container.field = value` is not part of their public interface.

## Inference and size estimates

The macro infers constructs and field types when expanding the definition.
Use expressions with inferable result types, and define helper functions and
constructs before the record declaration. A missing annotation or an expression
whose construct type cannot be inferred causes a macro-expansion error.

`estimatesize(Record)` runs with an initially empty container, without a particular
record instance. Static fields contribute their estimates. In a conditional
record, a field whose size calculation reads an unknown `this` property
contributes `UnboundedSize(0)`. This includes checks for an optional field's
presence. In a record with no conditional layouts, a dependent layout that
raises `MethodError` on an undefined field also contributes `UnboundedSize(0)`.

```jldoctest macro_fields
julia> estimatesize(Packet) == UnboundedSize(3)
true
```

The three known bytes are the two-byte magic and the one-byte count. The payload
length is unknown during estimation. This estimate does not read data or predict
the length of a specific packet.
