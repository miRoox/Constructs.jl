```@meta
CurrentModule = Constructs
DocTestSetup = :(using Constructs)
```

# Conditional Constructs

When an earlier tag or presence flag determines what comes next, use `if` in
an `@construct` record to select a field layout or a group of fields.
See [Conditional layouts](@ref).

[`Try`](@ref) chooses among alternative layouts and [`Optional`](@ref) supplies
a fallback when a layout cannot be read. Neither writes a discriminator or a
presence flag automatically. Both restore the input position before recovering
from a parsing failure, so use streams supporting `position` and `seek`.

## `Try`

`Try(first, second, rest...)` attempts deserialization in declaration order.
When a branch throws, the next branch starts from the same position. If the last
branch fails, its exception propagates. The default result type is the union
of the branch value types.

```jldoctest
julia> @enum Reply::UInt8 accepted=1 rejected=2

julia> reply = Try(Reply, UInt8);

julia> deserialize(reply, b"\x01") === accepted
true

julia> deserialize(reply, b"\x03")
0x03

julia> serialize(reply, rejected) == b"\x02"
true

julia> serialize(reply, 0x03) == b"\x03"
true
```

Order matters: `Try(UInt8, Reply)` always reads the byte as `UInt8`, because the
first branch already succeeds. The choice is based on success, including
validation, rather than on consuming the most bytes.

Serialization selects the first branch whose declared type accepts the value,
even when the second is more specific. If the first branch's type is a subtype
of the second's, serialization buffers the first branch's output and discards
it on failure before trying the second. Otherwise, a failure in the selected
branch propagates.

```jldoctest
julia> alternatives = Try(Const(0x01), UInt8);

julia> serialize(alternatives, 0x02) == b"\x02"
true

julia> serialize(Try(Adapter(UInt16le, Integer), UInt8), 0x01) == b"\x01\x00"
true
```

`Try{TU}(...)` sets an explicit common result type, for example
`Try{Integer}(Int8, UInt8)`. Every branch's value type must be a subtype of `TU`.
Size estimates take the union of the branch estimates; default-value lookup
tries the branches in order.

## `Optional`

`Optional(element, fallback=nothing)` tries to read `element`. On any parsing
exception it restores the input position and returns the fallback. Its result
type is normally `Union{T,typeof(fallback)}`.

```jldoctest
julia> io = IOBuffer(b"\x01");

julia> deserialize(Optional(UInt16be), io) === nothing
true

julia> position(io)
0

julia> deserialize(UInt8, io)
0x01

julia> serialize(Optional(UInt16be), nothing)
UInt8[]

julia> serialize(Optional(UInt16be), 0x0102) == b"\x01\x02"
true
```

When serializing, the element takes precedence even if the value also belongs
to the fallback type. A value belonging only to the fallback type writes zero
bytes. If the element type is a subtype of the fallback type (including when
both types are equal), serialization buffers the element and discards the
output if the attempt fails. Only the types matter, regardless of whether
the value equals the fallback.

```jldoctest
julia> serialize(Optional(UInt8, 0xff), 0xff) == b"\xff"
true

julia> serialize(Optional(Const(0x01), 0xff), 0x02)
UInt8[]
```

`Optional{TU}(element, fallback)` selects an explicit common type. The default
value is the fallback, and the size estimate includes zero bytes as well as
the element estimate.

## Recovery boundaries

Recovery catches parsing exceptions broadly, including validation errors and
errors from custom constructs. Choose a strict layout when such failures must
reach the caller. A missing optional field also cannot be distinguished from a
present field whose bytes happen to parse successfully; protocols with a
presence flag need to model that flag explicitly.

Only attempts that can fall back use a temporary `IOBuffer`. Its position starts
at zero and its memory use grows with the attempted output. A failed attempt
leaves the destination's position and contents unchanged. For example, the
first layout below writes two bytes before detecting that the field is too small.

```jldoctest
julia> layout = Try(Padded(UInt16le, 1), Adapter(UInt8, UInt16));

julia> serialize(layout, 0x0022) == [0x22]
true
```

The final branch writes directly and can leave partial output if it fails.
Errors and short writes while copying a successful attempt to the destination
propagate to the caller. Recovery cannot undo bytes already accepted by the
destination or side effects of callbacks.
