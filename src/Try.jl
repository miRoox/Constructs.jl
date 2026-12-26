abstract type Try{TU} <: Construct{TU} end

struct Try2{TU, T1, T2, TSubCon1<:Construct{T1}, TSubCon2<:Construct{T2}} <: Try{TU}
    subcon1::TSubCon1
    subcon2::TSubCon2

    # `T1<:TU, T2<:TU` cannot apply to type parameters
    Try2{TU, T1, T2, TSubCon1, TSubCon2}(c1::TSubCon1, c2::TSubCon2) where {TU, T1<:TU, T2<:TU, TSubCon1<:Construct{T1}, TSubCon2<:Construct{T2}} = new{TU, T1, T2, TSubCon1, TSubCon2}(c1, c2)
end

Try2{TU}(c1::TSubCon1, c2::TSubCon2) where {TU, T1<:TU, T2<:TU, TSubCon1<:Construct{T1}, TSubCon2<:Construct{T2}} = Try2{TU, T1, T2, TSubCon1, TSubCon2}(c1, c2)
Try2(c1::Construct{T1}, c2::Construct{T2}) where {T1, T2} = Try2{Union{T1, T2}}(c1, c2)

"""
    Try(T1|subcon1, T2|subcon2, ...) -> Construct{Union{T1, T2, ...}}
    Try{TU}(T1|subcon1, T2|subcon2, ...) -> Construct{TU}

Try each `subcon` and use the first successful one.

# Examples

Another non-exhaustive enum:

```jldoctest
julia> @enum Fruit::UInt8 apple=1 banana=2 orange=3

julia> deserialize(Try(Fruit, UInt8), b"\\x02")
banana::Fruit = 0x02

julia> deserialize(Try(Fruit, UInt8), b"\\x04")
0x04
```
"""
Try(ct1::Union{Type, Construct}, ct2::Union{Type, Construct}) = Try2(Construct(ct1), Construct(ct2))
Try{TU}(ct1::Union{Type, Construct}, ct2::Union{Type, Construct}) where {TU} = Try2{TU}(Construct(ct1), Construct(ct2))
Try(ct1::Union{Type, Construct}, ct2::Union{Type, Construct}, rest::Vararg{Union{Type, Construct}}) = Try2(Construct(ct1), Try(ct2, rest...))
Try{TU}(ct1::Union{Type, Construct}, ct2::Union{Type, Construct}, rest::Vararg{Union{Type, Construct}}) where {TU} = Try2{TU}(Construct(ct1), Try{TU}(ct2, rest...))

function deserialize(cons::Try2, s::IO; contextkw...)
    fallback = position(s)
    try
        deserialize(cons.subcon1, s; contextkw...)
    catch
        seek(s, fallback)
        deserialize(cons.subcon2, s; contextkw...)
    end
end

branchtype(cons::Try2, v::UndefProperty) = Union{branchtype(cons.subcon1, v), branchtype(cons.subcon2, v)}

function serialize(cons::Try2{TU, T1, T2}, s::IO, obj::Union{T1, T2}; contextkw...) where {TU, T1, T2}
    v = isplaceholder(cons, obj) ? resolved_default(cons, s, obj, contextkw) : obj
    serialize_choice(cons, s, v, contextkw)
end

# Specialize on the resolved value so Julia 1.10 can infer the stream result
# even when default(cons) can return several different types.
function serialize_choice(cons::Try2, s, v, contextkw)
    first = branchtype(cons.subcon1, v)
    v isa first || return serialize(cons.subcon2, s, v; contextkw...)
    if first <: branchtype(cons.subcon2, v)
        return serialize_or(cons.subcon1, s, v, contextkw) do
            serialize(cons.subcon2, s, v; contextkw...)
        end
    end
    serialize(cons.subcon1, s, v; contextkw...)
end

estimatesize(cons::Try2; contextkw...) = union(estimatesize(cons.subcon1; contextkw...), estimatesize(cons.subcon2; contextkw...))

function default(cons::Try2; contextkw...)
    try
        default(cons.subcon1; contextkw...)
    catch
        default(cons.subcon2; contextkw...)
    end
end
