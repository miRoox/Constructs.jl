
struct Optional{TU, T, TV, TSubCon<:Construct{T}} <: Wrapper{T, TU}
    subcon::TSubCon
    default::TV

    Optional{TU, T, TV, TSubCon}(subcon::TSubCon, default::TV) where {TU, T<:TU, TV<:TU, TSubCon<:Construct{T}} = new{TU, T, TV, TSubCon}(subcon, default)
end

"""
    Optional(T|subcon, [default = nothing]) -> Construct{Union{T, TV}}
    Optional{TU}(T|subcon, [default = nothing]) -> Construct{TU}

Optional construct with a `default` value.

# Arguments

- `TU`: the common type of the construct and the default value.
- `T<:TU`: the type of the sub construct.
- `TV<:TU`: the type of the default value.
- `subcon::Construct{T}`: the sub construct.
- `default::TV`: the default value.
"""
Optional(sub::Union{Type{T}, Construct{T}}, default::TV = nothing) where {T, TV} = Optional{Union{T, TV}}(sub, default)
Optional{TU}(subcon::TSubCon, default::TV = nothing) where {TU, T<:TU, TV<:TU, TSubCon<:Construct{T}} = Optional{TU, T, TV, TSubCon}(subcon, default)
Optional{TU}(::Type{T}, default::TV = nothing) where {TU, T<:TU, TV<:TU} = Optional{TU}(Construct(T), default)

function deserialize(cons::Optional, s::IO; contextkw...)
    fallback = position(s)
    try
        deserialize(cons.subcon, s; contextkw...)
    catch
        seek(s, fallback)
        cons.default
    end
end

branchtype(cons::Optional{TU, T, TV}, v::UndefProperty) where {TU, T, TV} = Union{branchtype(cons.subcon, v), TV}

function serialize(cons::Optional{TU, T, TV}, s::IO, obj::Union{T, TV}; contextkw...) where {TU, T, TV}
    v = isplaceholder(cons, obj) ? resolved_default(cons, s, obj, contextkw) : obj
    element = branchtype(cons.subcon, v)
    v isa element || return 0
    if element <: TV
        return serialize_or(() -> 0, cons.subcon, s, v, contextkw)
    end
    serialize(cons.subcon, s, v; contextkw...)
end

estimatesize(cons::Optional; contextkw...) = union(estimatesize(cons.subcon; contextkw...), ExactSize(0))

default(cons::Optional; contextkw...) = cons.default
