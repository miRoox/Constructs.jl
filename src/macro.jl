macro sym(names...)
    Expr(:block,
        map(name -> Expr(:(=), esc(name), Expr(:call, GlobalRef(Core, :Symbol), QuoteNode(name))), names)...,
        :nothing
    )
end

"""
    this

Placeholder to access properties of the current object in [`@construct`](@ref) context.
"""
const this = :this

"""
    @construct [ConstructName] structdefinition

Generate a [`Construct`](@ref) subtype with `ConstructName` for the given `struct`.

# Examples

```jldoctest
julia> @construct struct Bitmap
           ::Const(b"BMP")
           width::UInt16le
           height::UInt16le
           pixel::SizedArray(UInt8, this.height, this.width)
       end

julia> deserialize(Bitmap, b"BMP\\x03\\x00\\x02\\x00\\x01\\x02\\x03\\x04\\x05\\x06")
Bitmap(0x0003, 0x0002, UInt8[0x01 0x03 0x05; 0x02 0x04 0x06])

julia> serialize(Bitmap(2, 3, UInt8[1 2; 4 6; 8 9]))
13-element Vector{UInt8}:
 0x42
 0x4d
 0x50
 0x02
 0x00
 0x03
 0x00
 0x01
 0x04
 0x08
 0x02
 0x06
 0x09

julia> estimatesize(Bitmap)
UnboundedSize(0x0000000000000007)
```
"""
macro construct(structdef::Expr)
    construct_impl(__module__, __source__, gensym("CustomConstruct"), structdef)
end

macro construct(constructname::Symbol, structdef::Expr)
    construct_impl(__module__, __source__, constructname, structdef)
end

deducetype(f::Function, ts...) = Union{Base.return_types(f, Tuple{ts...})...}

constructtype2(::Type{<:Construct{T}}) where {T} = T
constructtype2(::Type{<:Type{T}}) where {T} = T

# One stored slot per name, and a separate executable layout in wire order.
mutable struct FieldSlot
    name::Symbol
    line::LineNumberNode
    hidden::Bool
    type::Type
    temporary::Type
end

struct OtherStructInfo
    expr::Any
    line::LineNumberNode
end

abstract type LayoutNode end

mutable struct FieldLayout <: LayoutNode
    name::Symbol
    cons::Any
    # Bindings from enclosing RHS blocks, needed when analyzing a leaf in isolation.
    prefix::Vector{Any}
    hidden::Bool
    line::LineNumberNode
end

analysisexpr(field::FieldLayout) = Expr(:block, field.prefix..., field.cons)

mutable struct LayoutBlock
    nodes::Vector{LayoutNode}
    names::Set{Symbol}
    canreturn::Bool
end
LayoutBlock() = LayoutBlock(LayoutNode[], Set{Symbol}(), true)

struct ConditionalLayout <: LayoutNode
    condition::Any
    yes::LayoutBlock
    no::LayoutBlock
end

layoutnames(field::FieldLayout) = (field.name,)
layoutnames(branch::ConditionalLayout) = union(branch.yes.names, branch.no.names)

function addlayout!(block, node)
    for name in layoutnames(node)
        name in block.names && error("duplicate field on the same layout path: $name")
        push!(block.names, name)
    end
    push!(block.nodes, node)
    block
end

isconditional(ex) = ex isa Expr && ex.head in (:if, :elseif)

function parseconditional(parsearm, m, ex, setup=())
    condition = Expr(:block, setup..., macroexpand(m, ex.args[1]))
    yes = parsearm(ex.args[2])
    no = length(ex.args) == 3 ? parsearm(ex.args[3]) : LayoutBlock()
    ConditionalLayout(condition, yes, no)
end

function parsefield(m, name, raw, hidden, line, prefix=Any[])
    # An arm may bind local values before returning a nested conditional.
    setup = Any[]
    if Meta.isexpr(raw, :block) && !isempty(raw.args) && isconditional(last(raw.args))
        append!(setup, (macroexpand(m, stmt) for stmt in raw.args[1:end-1]))
        raw = last(raw.args)
    end
    if isconditional(raw)
        return parseconditional(m, raw, setup) do arm
            field = parsefield(m, name, arm, hidden, line, vcat(prefix, setup))
            addlayout!(LayoutBlock(), field)
        end
    end
    FieldLayout(name, macroexpand(m, raw), prefix, hidden, line)
end

function parselayout(m, body, line, declarations, slots; inbranch=false)
    block = LayoutBlock()
    for node in (Meta.isexpr(body, :block) ? body.args : (body,))
        if node isa LineNumberNode
            line = node
        elseif isconditional(node)
            branch = parseconditional(m, node) do arm
                parselayout(m, arm, line, declarations, slots; inbranch=true)
            end
            addlayout!(block, branch)
        elseif Meta.isexpr(node, :(::))
            anonymous = length(node.args) == 1
            lhs = anonymous ? gensym("(anonymous)") : first(node.args)
            hidden = anonymous || Meta.isexpr(lhs, :vect, 1)
            name = Meta.isexpr(lhs, :vect, 1) ? only(lhs.args) : lhs
            name isa Symbol || error("invalid syntax: invalid field $lhs.")
            slot = get!(slots, name) do
                field = FieldSlot(name, line, hidden, Any, Union{})
                push!(declarations, field)
                field
            end
            slot.hidden &= hidden
            addlayout!(block, parsefield(m, name, last(node.args), hidden, line))
        elseif node isa Symbol
            error("invalid syntax: please specify a type/construct for $node.")
        elseif inbranch
            error("expected a field declaration or conditional layout, got $node")
        else
            push!(declarations, OtherStructInfo(node, line))
        end
    end
    block
end

function inferlayout!(m, block, names, types, slots; conditional=false)
    for node in block.nodes
        if !block.canreturn
            # Declarations after a rejecting expression never supply a value.
            for name in layoutnames(node)
                types[name] = Union{}
            end
        elseif node isa ConditionalLayout
            # Each arm sees the types already known on its own execution path.
            branchnames = layoutnames(node)
            armtypes = map((node.yes, node.no)) do arm
                state = copy(types)
                for name in setdiff(branchnames, arm.names)
                    state[name] = Nothing
                end
                inferlayout!(m, arm, names, state, slots; conditional=true)
                if !arm.canreturn
                    # A rejected path can set or clear slots before it throws,
                    # but none of those values reach the record constructor.
                    for name in branchnames
                        slot = slots[name]
                        slot.temporary = Union{slot.temporary, state[name]}
                        state[name] = Union{}
                    end
                end
                state
            end
            for name in branchnames
                types[name] = Union{armtypes[1][name], armtypes[2][name]}
            end
            block.canreturn = node.yes.canreturn || node.no.canreturn
        else
            thistype = NamedTuple{names, Tuple{(types[name] for name in names)...}}
            func = Core.eval(m, Expr(:->, this, Expr(:block, node.line, analysisexpr(node))))
            inferred = deducetype(func, thistype)
            if inferred === Union{}
                conditional || error("Cannot deduce type for $(node.cons).")
                types[node.name] = Union{}
                block.canreturn = false
                continue
            end
            hasmethod(constructtype2, Tuple{Type{inferred}}) ||
                error("$(node.cons) is neither a construct nor a type.")
            T = types[node.name] = constructtype2(inferred)
            if T === Union{}
                block.canreturn = false
            elseif !conditional && T isa inferred
                node.cons = Construct(T)
            end
        end
    end
    types
end

function construct_impl(m::Module, source::LineNumberNode, constructname::Symbol, structdef::Expr)
    if structdef.head == :struct
        infos = Union{FieldSlot, OtherStructInfo}[]
        slots = Dict{Symbol, FieldSlot}()
        layout = parselayout(m, structdef.args[3], source, infos, slots)
        fields = FieldSlot[info for info in infos if info isa FieldSlot]
        names = Tuple(field.name for field in fields)
        types = inferlayout!(m, layout, names, Dict{Symbol, Type}(name => Any for name in names), slots)
        layout.canreturn || error("Cannot deduce a returning layout for $(structdef.args[2]).")
        for field in fields
            field.type = types[field.name]
        end
        structname = getdefname(structdef)
        # Helper: wrap a definition in Expr(:toplevel, ...) so that struct/method
        # definitions don't introduce implicit local bindings in the caller's
        # local scope (Julia >= 1.12 enforces stricter local-binding rules).
        # The user-visible struct definition is kept at the original position
        # so that names like `Bitmap` remain available in the surrounding scope.
        astoplevel(def) = VERSION >= v"1.12-" ? Expr(:toplevel, source, def) : def
        defs = Vector()
        push!(defs, Expr(:macrocall,
            GlobalRef(Core, Symbol("@__doc__")),
            source,
            replacestructdef(structdef, infos)
        ))
        append!(defs, map(astoplevel, generateconstructdef(constructname, structname)))
        append!(defs, map(astoplevel, generatecontainerdef(structname, fields)))
        push!(defs, astoplevel(generateserializemethod(constructname, structname, layout)))
        push!(defs, astoplevel(generatedeserializemethod(constructname, structname, fields, layout)))
        push!(defs, astoplevel(generateestimatesizemethod(constructname, structname, layout)))
        expr = Expr(:block)
        for def in defs
            push!(expr.args, source)
            push!(expr.args, def)
        end
        expr
    else
        error("invalid syntax: @construct must be used with a struct type definition.")
    end
end

function replacestructdef(structdef, infos)
    body = Expr(:block)
    for info in infos
        info isa FieldSlot && info.hidden && continue
        declaration = info isa FieldSlot ? Expr(:(::), info.name, info.type) : info.expr
        push!(body.args, info.line, declaration)
    end
    Expr(:struct, structdef.args[1], esc(structdef.args[2]), body)
end

function generateconstructdef(constructname::Symbol, structname::Symbol)
    tuple(
        Expr(:struct,
            false,
            Expr(:(<:), esc(constructname), Expr(:curly, GlobalRef(Constructs, :Construct), esc(structname))),
            Expr(:block),
        ),
        Expr(:function,
            Expr(:call,
                GlobalRef(Constructs, :Construct),
                Expr(:(::), Expr(:curly, Type, esc(structname)))
            ),
            Expr(:block,
                Expr(:call, esc(constructname))
            ),
        )
    )
end

function generatecontainerdef(structname::Symbol, fields::Vector{FieldSlot})
    containername = gensym("ShadowContainer")
    bodyexpr = Expr(:block)
    sizehint!(bodyexpr.args, 2 * length(fields))
    for field in fields
        push!(bodyexpr.args, field.line)
        push!(bodyexpr.args, Expr(:(::), field.name, Union{field.type, field.temporary, UndefProperty{field.type}}))
    end
    tuple(
        Expr(:struct,
            true,
            Expr(:(<:), esc(containername), Expr(:curly, GlobalRef(Constructs, :ShadowContainer), esc(structname))),
            bodyexpr,
        ),
        Expr(:function,
            Expr(:call,
                Expr(:curly, GlobalRef(Constructs, :Container), esc(structname)),
            ),
            Expr(:block,
                Expr(:call,
                    esc(containername),
                    Iterators.map(field -> UndefProperty{field.type}(), fields)...
                )
            )
        )
    )
end

function checkfieldtype(layout, value, context)
    T = constructtype(layout)
    value isa T || throw(ValidationError("$(context[pathkw]) expects $T, got $(typeof(value))"))
end

# Emit each selected layout once so a hidden field uses the same construct for
# its default and its write. Ordinary fields retain their usual conversion rules.
function fieldio(field, operation, conditional)
    name = QuoteNode(field.name)
    layout = escape_excludes(field.cons, [this])
    context = :(with_property(contextkw, $name))
    if operation == :deserialize
        return :(setcontainerproperty!(this, $name, deserialize($layout, s; $context...)))
    end
    field.hidden && (layout = :(Construct($layout)))
    value = field.hidden ? :(default(cons; kw...)) : :(getproperty(this, $name))
    body = quote
        cons = $layout
        kw = $context
        fieldvalue = $value
    end
    conditional && push!(body.args, :(checkfieldtype(cons, fieldvalue, kw)))
    # A hidden Overwrite already ran its getter in default. For a stored
    # field, apply it once before passing the logical value to the child.
    writer = field.hidden ? :(cons isa Overwrite ? subcon(cons) : cons) : :cons
    push!(body.args, quote
        writer, written = preparefield($writer, fieldvalue, kw)
        result += serialize(writer, s, written; kw...)
        if $(field.hidden) || cons isa Overwrite
            setcontainerproperty!(this, $name, written)
        end
    end)
    body
end

function layoutio(block, operation; conditional=false)
    body = Expr(:block)
    for node in block.nodes
        if node isa ConditionalLayout
            arms = map((node.yes, node.no)) do arm
                clear = [:(setcontainerproperty!(this, $(QuoteNode(name)), nothing))
                         for name in setdiff(layoutnames(node), arm.names)]
                Expr(:block, clear..., layoutio(arm, operation; conditional=true))
            end
            push!(body.args, Expr(:if, escape_excludes(node.condition, [this]), arms...))
        else
            push!(body.args, node.line, fieldio(node, operation, conditional))
        end
    end
    body
end

function generateserializemethod(constructname, structname, layout)
    :(function $(GlobalRef(Constructs, :serialize))(::$(esc(constructname)), s::IO,
                                                    val::$(esc(structname)); contextkw...)
        this = Container(val)
        result = 0
        $(layoutio(layout, :serialize))
        result
    end)
end

function generatedeserializemethod(constructname, structname, fields, layout)
    values = [:(getproperty(this, $(QuoteNode(f.name)))) for f in fields if !f.hidden]
    :(function $(GlobalRef(Constructs, :deserialize))(::$(esc(constructname)), s::IO; contextkw...)
        this = Container{$(esc(structname))}()
        $(layoutio(layout, :deserialize))
        $(esc(structname))($(values...))
    end)
end

# Stop estimation at the point a layout actually reads an unknown field. An
# undefined placeholder would look like a present value to isnothing or ===.
struct UnknownSizeInput <: Exception end
struct SizeProbe{T, C<:Container{T}} <: Container{T}
    container::C
end
function Base.getproperty(probe::SizeProbe, name::Symbol)
    value = getproperty(getfield(probe, :container), name)
    value isa UndefProperty && throw(UnknownSizeInput())
    value
end
Base.propertynames(probe::SizeProbe, private::Bool=false) = propertynames(getfield(probe, :container), private)

function sizeexpression(branch::ConditionalLayout, unknown)
    branch.yes.canreturn || return sizeexpression(branch.no, unknown)
    branch.no.canreturn || return sizeexpression(branch.yes, unknown)
    :(union($(sizeexpression(branch.yes, unknown)), $(sizeexpression(branch.no, unknown))))
end

function sizeexpression(block::LayoutBlock, unknown)
    # Use local subtotals for whole arms so fields within an arm stay correlated.
    total = gensym(:size)
    body = Expr(:block, :($total = ConstructSize(0)))
    for node in block.nodes
        if node isa ConditionalLayout
            estimate = sizeexpression(node, unknown)
        else
            push!(body.args, node.line)
            layout = escape_excludes(analysisexpr(node), [this])
            estimate = :(try
                estimatesize($layout; with_property(contextkw, $(QuoteNode(node.name)))...)
            catch ex
                ex isa $unknown || rethrow()
                UnboundedSize(0)
            end)
        end
        push!(body.args, :($total += $estimate))
    end
    push!(body.args, total)
    body
end

function generateestimatesizemethod(constructname, structname, layout)
    container = :(Container{$(esc(structname))}())
    conditional = any(node -> node isa ConditionalLayout, layout.nodes)
    input = conditional ? :(SizeProbe($container)) : container
    unknown = conditional ? UnknownSizeInput : MethodError
    :(function $(GlobalRef(Constructs, :estimatesize))(::$(esc(constructname)); contextkw...)
        this = $input
        $(sizeexpression(layout, unknown))
    end)
end

function escape_excludes(expr::Expr, excludes::Vector{Symbol})
    if expr.head in [:meta, :quote, :macrocall]
        expr
    else
        Expr(expr.head, map(arg -> escape_excludes(arg, excludes), expr.args)...)
    end
end
function escape_excludes(sym::Symbol, excludes::Vector{Symbol})
    if sym in excludes
        sym
    else
        esc(sym)
    end
end
escape_excludes(other, ::Vector{Symbol}) = other

getdefname(name::Symbol) = name
getdefname(sym::GlobalRef) = sym.name
function getdefname(expr::Expr)
    if expr.head == :struct
        getdefname(expr.args[2])
    elseif expr.head in [:abstract, :(<:), :curly, :call, :function, :(=), :where]
        getdefname(expr.args[1])
    else
        error("syntax error: invalid definition $expr.")
    end
end
