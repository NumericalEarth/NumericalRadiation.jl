"""
$(TYPEDEF)

Per-column scratch storage for [`streaming_shortwave_fluxes!`](@ref): five
layer vectors of length `Nz` and two interface vectors of length `Nz + 1`.
On the host `V` and `F` are `Vector{FT}`; a host kernel hands in views of one row
of its own device matrices instead, so the solver never allocates. Layer and
interface storage may have different types when array sizes are encoded in the
type, as in Reactant kernels. Every element is written before it is read, so
the storage need not be initialized.

Fields:
- `reflectance`: Layer diffuse reflectance, length `Nz`
- `transmittance`: Layer diffuse transmittance, length `Nz`
- `direct_reflectance`: Layer reflectance of the direct beam into the diffuse upward stream, length `Nz`
- `direct_diffuse_transmittance`: Layer transmittance of the direct beam into the diffuse downward stream, length `Nz`
- `direct_flux`: Normal-incidence direct-beam flux (W m⁻²) at the bottom of each layer, length `Nz`
- `stack_albedo`: Diffuse albedo of the stack below each interface, length `Nz + 1`
- `source`: Upward diffuse source (W m⁻²) of the stack below each interface, length `Nz + 1`
"""
struct ShortwaveColumnScratch{V, F}
    reflectance::V
    transmittance::V
    direct_reflectance::V
    direct_diffuse_transmittance::V
    direct_flux::V
    stack_albedo::F
    source::F
end

"""
$(TYPEDSIGNATURES)

Allocate host scratch storage of element type `FT`, passed as the first
positional argument, for a column of `Nz` layers.
"""
function ShortwaveColumnScratch(::Type{FT}, Nz) where FT
    reflectance = Vector{FT}(undef, Nz)
    transmittance = Vector{FT}(undef, Nz)
    direct_reflectance = Vector{FT}(undef, Nz)
    direct_diffuse_transmittance = Vector{FT}(undef, Nz)
    direct_flux = Vector{FT}(undef, Nz)
    stack_albedo = Vector{FT}(undef, Nz + 1)
    source = Vector{FT}(undef, Nz + 1)
    return ShortwaveColumnScratch(reflectance, transmittance, direct_reflectance, direct_diffuse_transmittance,
                                  direct_flux, stack_albedo, source)
end

"""
$(TYPEDSIGNATURES)

Allocate `Float64` host scratch storage for a column of `Nz` layers.
"""
ShortwaveColumnScratch(Nz::Integer) = ShortwaveColumnScratch(Float64, Nz)

Base.eltype(::ShortwaveColumnScratch{V}) where V = eltype(V)

@inline gpoint_albedo(albedo::Number, g) = albedo
@inline gpoint_albedo(albedo, g) = @inbounds albedo[g]

"""
$(TYPEDSIGNATURES)

The cosine of the solar zenith angle that the adding method uses, `max(μ₀, √eps(FT))`.
"""
@inline shortwave_zenith_cosine(::Type{FT}, μ₀) where FT = max(FT(μ₀), sqrt(eps(FT)))

"""
$(TYPEDSIGNATURES)

Delta-Eddington two-stream coefficients of one layer for the adding method, from its absorption and scattering
optical depths `τₐ` and `τₛ` and asymmetry factor `𝒢` at the zenith cosine `μ₀` of
[`shortwave_zenith_cosine`](@ref): the diffuse reflectance and transmittance, the reflectance and transmittance of
the direct beam into the diffuse streams, and the direct transmittance. A layer depends on no other layer, so the
coefficients of a column may be computed in any order, or all at once.
"""
@inline function shortwave_layer_coefficients(::Type{FT}, μ₀, τₐ, τₛ, 𝒢) where FT
    τₐ = max(FT(τₐ), zero(FT))
    τₛ = max(FT(τₛ), zero(FT))
    τ = τₐ + τₛ
    ω = ifelse(τ == zero(FT), zero(FT), τₛ / τ)
    𝒢 = clamp(FT(𝒢), -one(FT), one(FT))
    return shortwave_two_stream_layer(FT, μ₀, τ, ω, 𝒢)
end

"""
$(TYPEDSIGNATURES)

Add the `weight`-scaled fluxes of one g point to `flux_up` and `flux_down` (length `Nz + 1`, top down) from the
layer coefficients in `scratch`: the three sweeps of the two-stream adding method. On entry `scratch.direct_flux`
holds the direct transmittance of every layer ([`shortwave_layer_coefficients`](@ref)); on return it holds the
direct flux at the bottom of every layer. `scratch.direct_diffuse_transmittance` is overwritten too, with its product
with the direct flux at the top of the layer. `μ₀` is the cosine of [`shortwave_zenith_cosine`](@ref), and
`direct_albedo` and `diffuse_albedo` are numbers.
"""
@inline function shortwave_adding_sweeps!(flux_up, flux_down, weight, μ₀, toa_irradiance, direct_albedo, diffuse_albedo,
                                          Nz, scratch::ShortwaveColumnScratch)
    FT = eltype(flux_up)
    incoming_normal = FT(toa_irradiance) / μ₀
    w = FT(weight)

    reflectance = scratch.reflectance
    transmittance = scratch.transmittance
    direct_reflectance = scratch.direct_reflectance
    direct_diffuse_transmittance = scratch.direct_diffuse_transmittance
    direct_flux = scratch.direct_flux
    stack_albedo = scratch.stack_albedo
    source = scratch.source

    # Top down: the direct beam, attenuated by the direct transmittance of every layer above. `source` holds the beam at
    # the top of layer k until the next sweep has used it: no sweep then reads the layer above, or carries a value loaded
    # from there. Both make Reactant index whole arrays, which moves them between devices.
    direct_above = incoming_normal
    @inbounds for k in 1:Nz
        source[k] = direct_above
        direct_above *= direct_flux[k]
        direct_flux[k] = direct_above
    end
    direct_surface = direct_above

    # Bottom up (adding): diffuse albedo and upward diffuse source of the
    # stack below each interface, starting from the surface.
    below = FT(diffuse_albedo)
    source_below = FT(direct_albedo) * direct_surface * μ₀
    @inbounds stack_albedo[Nz + 1] = below
    @inbounds source[Nz + 1] = source_below
    @inbounds for n in 1:Nz # counting upwards: see `no_scattering_longwave_sweeps!`
        k = Nz + 1 - n
        direct_above = source[k]
        inverse_denominator = inv(one(FT) - below * reflectance[k])
        upward_below = source_below + below * direct_diffuse_transmittance[k] * direct_above
        source_below = direct_reflectance[k] * direct_above + transmittance[k] * upward_below * inverse_denominator
        below = reflectance[k] + transmittance[k] * transmittance[k] * below * inverse_denominator
        source[k] = source_below
        stack_albedo[k] = below
        direct_diffuse_transmittance[k] *= direct_above
    end

    # Top down: downward diffuse flux through the stack, then the interface
    # fluxes. The denominator is recomputed rather than stored.
    flux_diffuse = zero(FT)
    unstored = unstored_interfaces(flux_up)
    if unstored == 0
        add_flux!(flux_up, 1, w * @inbounds(source[1]))
        add_flux!(flux_down, 1, w * (incoming_normal * μ₀))
    end
    @inbounds for k in 1:Nz
        below = stack_albedo[k + 1]
        inverse_denominator = inv(one(FT) - below * reflectance[k])
        flux_diffuse = (transmittance[k] * flux_diffuse +
                        reflectance[k] * source[k + 1] +
                        direct_diffuse_transmittance[k]) * inverse_denominator
        if k >= unstored
            add_flux!(flux_up, k + 1, w * (below * flux_diffuse + source[k + 1]))
            add_flux!(flux_down, k + 1, w * (flux_diffuse + direct_flux[k] * μ₀))
        end
    end

    return nothing
end

"""
$(TYPEDSIGNATURES)

Add the `weight`-scaled fluxes of g point `g` to `flux_up` and `flux_down`
(length `Nz + 1`, top down), by the two-stream adding method of
[`streaming_shortwave_fluxes!`](@ref) with scalar `direct_albedo` and
`diffuse_albedo`; `μ₀` is clamped to `√eps(FT)` here.
"""
@inline function add_shortwave_gpoint_fluxes!(flux_up, flux_down, layer_optics, g, weight,
                                              μ₀, toa_irradiance, direct_albedo, diffuse_albedo,
                                              Nz, scratch::ShortwaveColumnScratch)
    FT = eltype(flux_up)
    μ₀ = shortwave_zenith_cosine(FT, μ₀)

    # Delta-Eddington two-stream properties of each layer
    @inbounds for k in 1:Nz
        scratch.reflectance[k], scratch.transmittance[k], scratch.direct_reflectance[k],
            scratch.direct_diffuse_transmittance[k], scratch.direct_flux[k] =
            shortwave_layer_coefficients(FT, μ₀, layer_optics(g, k)...)
    end

    shortwave_adding_sweeps!(flux_up, flux_down, weight, μ₀, toa_irradiance, direct_albedo, diffuse_albedo, Nz, scratch)

    return nothing
end

"""
$(TYPEDSIGNATURES)

Clear-sky shortwave interface fluxes of one column by the two-stream adding
method of ecRad, with every g point streamed through one
[`ShortwaveColumnScratch`](@ref) and accumulated in place. `flux_up` and
`flux_down` have length `Nz + 1`, are ordered top down (index 1 at the
top of the atmosphere), and are zeroed here; `FT = eltype(flux_up)`.

`layer_optics(g, k)` returns the tuple `(τₐ, τₛ, 𝒢)`
of layer `k` for g point `g`; the single-scattering albedo
`ω = τₛ / (τₐ + τₛ)` and the total optical depth
are formed here, and every layer passes through
[`shortwave_two_stream_layer`](@ref), which applies delta-Eddington scaling.
`weights[g]` scales the g point's contribution. `direct_albedo` and
`diffuse_albedo` are broadband numbers or per-g-point indexables.

`toa_irradiance` is the downwelling shortwave flux through a horizontal
surface at the top of the atmosphere, `S₀ μ₀` for solar constant `S₀`, so the
normal-incidence flux entering the adding sweeps is
`toa_irradiance / max(μ₀, √eps(FT))`. The same clamped `μ₀` is used throughout,
matching [`shortwave_path_factor`](@ref). A host that passes
`toa_irradiance = S₀ max(μ₀, 0)` therefore gets exact zeros, and no `NaN`, at
night (`μ₀ ≤ 0`).

Allocation-free; `scratch` may hold views into a host's own arrays.
"""
@inline function streaming_shortwave_fluxes!(flux_up, flux_down, layer_optics, μ₀, toa_irradiance,
                                             direct_albedo, diffuse_albedo, weights, Ng, Nz,
                                             scratch::ShortwaveColumnScratch)
    FT = eltype(flux_up)
    for k in unstored_interfaces(flux_up) + 1:Nz + 1
        set_flux!(flux_up, k, zero(FT))
        set_flux!(flux_down, k, zero(FT))
    end
    for g in 1:Ng
        add_shortwave_gpoint_fluxes!(flux_up, flux_down, layer_optics, g, @inbounds(weights[g]), μ₀, toa_irradiance,
                                     gpoint_albedo(direct_albedo, g), gpoint_albedo(diffuse_albedo, g), Nz, scratch)
    end
    return nothing
end
