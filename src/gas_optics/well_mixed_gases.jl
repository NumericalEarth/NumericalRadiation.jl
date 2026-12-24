"""
$(TYPEDSIGNATURES)

Return `model` with the gases of `mole_fractions` merged into its dry-air table. `mole_fractions` holds the
constant mole fractions of well-mixed gases relative to dry air, for example `(CO₂ = 420e-6, CH₄ = 1.9e-6)`.

The optical depth of a layer is a sum over gases of an interpolated coefficient times a layer amount. The
amount of a well-mixed gas is a constant times the amount of dry air, so the sum over these gases is one
table, formed here once, times the dry-air amount. Every gas left out saves the four table values that a
layer reads per g point. Gases whose longwave and shortwave tables are zero everywhere are left out as well,
such as `:H₂O` when its absorption comes from the table with a mole-fraction dimension.

The merged model takes the same layer amounts as `model`; amounts of the merged gases are ignored. Its optical
depths equal those of `model` to rounding. The tables must be on the host.
"""
function merge_well_mixed_gases(model::EcCKDTabulatedGasOpticsModel{FT}, mole_fractions::NamedTuple) where FT
    names = gas_names(model)
    :dry_air in names || throw(ArgumentError("merging well-mixed gases requires a model with :dry_air; got $names"))
    :dry_air in keys(mole_fractions) && throw(ArgumentError("mole fractions are relative to :dry_air and must not include it"))
    unknown = setdiff(keys(mole_fractions), names)
    isempty(unknown) || throw(ArgumentError("the model has no gases $unknown; it has $names"))

    amounts_per_dry_air = merge(mole_fractions, (; dry_air = 1))
    kept = Tuple(name for (j, name) in enumerate(names)
                 if name === :dry_air || !(haskey(amounts_per_dry_air, name) || has_zero_tables(model, j)))

    merge_table(table) = merge_absorption_table(table, names, kept, amounts_per_dry_air, model.gas_reference_mole_fractions)
    position(name) = findfirst(==(name), names)
    references = [name === :dry_air ? zero(FT) : model.gas_reference_mole_fractions[position(name)] for name in kept]

    fields = NamedTuple(name => getfield(model, name) for name in fieldnames(typeof(model)))
    fields = merge(fields, (; gas_reference_mole_fractions = references,
                              longwave_absorption = merge_table(model.longwave_absorption),
                              shortwave_absorption = merge_table(model.shortwave_absorption)))
    arrays = Base.front(values(fields)) # all fields but the Stefan–Boltzmann constant
    return EcCKDTabulatedGasOpticsModel{FT, kept, map(typeof, arrays)...}(values(fields)...)
end

has_zero_tables(model, j) = all(iszero, view(model.longwave_absorption, :, j, :, :)) &&
                            all(iszero, view(model.shortwave_absorption, :, j, :, :))

# The sum is formed in double precision: terms below a gas's reference mole fraction are negative
function merge_absorption_table(table, names, kept, amounts_per_dry_air, reference_mole_fractions)
    Ng, _, Np, NT = size(table)
    dry_air = zeros(Float64, Ng, Np, NT)
    for (j, name) in enumerate(names)
        haskey(amounts_per_dry_air, name) || continue
        amount = Float64(amounts_per_dry_air[name]) - Float64(reference_mole_fractions[j])
        dry_air .+= amount .* view(table, :, j, :, :)
    end

    merged = similar(table, Ng, length(kept), Np, NT)
    for (m, name) in enumerate(kept)
        merged[:, m, :, :] .= name === :dry_air ? dry_air : view(table, :, findfirst(==(name), names), :, :)
    end
    return merged
end
