module TestWellMixedGases

using Test
using NumericalRadiation
using NCDatasets

const χ = (CO₂ = 420e-6, CH₄ = 1.9e-6, N₂O = 0.33e-6, CFC₁₁ = 0.23e-9, CFC₁₂ = 0.52e-9)
const names = (:dry_air, :H₂O, :O₃, :CO₂, :CH₄, :N₂O, :CFC₁₁, :CFC₁₂)

layer(FT, n) = (dry_air = FT(n), H₂O = FT(3e-3n), O₃ = FT(1e-6n), map(x -> FT(x) * FT(n), χ)...)

function synthetic_model(FT)
    Ng, Np, NT, Nh = 2, 3, 4, 3
    absorption(scale) = FT[scale * (g + j) * (1 + iᵖ / 10 + iᵀ / 7) * (names[j] !== :H₂O) for g in 1:Ng, j in eachindex(names), iᵖ in 1:Np, iᵀ in 1:NT]
    vapor(scale) = FT[scale * g * iᵖ * iᵀ * iʰ for g in 1:Ng, iᵖ in 1:Np, iᵀ in 1:NT, iʰ in 1:Nh]
    return EcCKDTabulatedGasOpticsModel(; names,
        pressure_grid = FT[1e3, 1e4, 1e5],
        temperature_grid = FT[200, 230, 260, 290],
        water_vapor_mole_fraction_grid = FT[1e-4, 1e-3, 1e-2],
        gas_reference_mole_fractions = FT[0, 0, 0, 415e-6, 1.921e-6, 0.332e-6, 0, 0],
        longwave_absorption = absorption(1e-3),
        shortwave_absorption = absorption(1e-5),
        longwave_water_vapor_absorption = vapor(1e-2),
        shortwave_water_vapor_absorption = vapor(1e-4),
        lookup_search = FixedBinarySearch())
end

function test_same_optical_depths(model, merged, FT; rtol)
    for p in FT[50, 2e3, 3e4, 1e5], T in FT[190, 233, 288], n in FT[5, 900]
        gases = layer(FT, n)
        stencil = gas_optics_stencil(model, p, T, gases.H₂O / gases.dry_air)
        @test stencil === gas_optics_stencil(merged, p, T, gases.H₂O / gases.dry_air)
        for g in eachindex(model.longwave_weights)
            @test longwave_optical_depth(merged, g, gases, stencil) ≈ longwave_optical_depth(model, g, gases, stencil) rtol = rtol
        end
        for g in eachindex(model.shortwave_weights)
            @test shortwave_optical_depth(merged, g, gases, stencil) ≈ shortwave_optical_depth(model, g, gases, stencil) rtol = rtol
        end
    end
end

@testset "Well-mixed gases merged into the dry air" begin
    @testset "synthetic tables, $FT" for FT in (Float32, Float64)
        model = synthetic_model(FT)
        merged = merge_well_mixed_gases(model, χ)
        @test eltype(merged) == FT
        @test gas_names(merged) == (:dry_air, :O₃)
        @test gas_names(merge_well_mixed_gases(model, (; CO₂ = 420e-6))) == (:dry_air, :O₃, :CH₄, :N₂O, :CFC₁₁, :CFC₁₂)
        @test merged.lookup_search === model.lookup_search
        test_same_optical_depths(model, merged, FT; rtol = 100eps(FT))
        gases = layer(FT, 100)
        stencil = gas_optics_stencil(merged, FT(3e4), FT(250), FT(3e-3))
        longwave_optical_depth(merged, 1, gases, stencil)
        @test (@allocated longwave_optical_depth(merged, 1, gases, stencil)) == 0
        # The H₂O table still reads the amount of a gas that is no longer named
        @test layer_gases(gases, Val(gas_names(merged)), 1).H₂O == gases.H₂O
    end

    @testset "what cannot be merged" begin
        model = synthetic_model(Float64)
        @test_throws ArgumentError merge_well_mixed_gases(model, (; CO = 1e-7))
        @test_throws ArgumentError merge_well_mixed_gases(model, (; dry_air = 1))
    end

    @testset "reference tables" begin
        if any(isnothing, values(reference_ecckd_definition_paths("32x32"; require = false)))
            @test_skip "ecRad data artifact not installed"
        else
            model = read_reference_ecckd_gas_optics(Float64, "32x32"; names)
            merged = merge_well_mixed_gases(model, χ)
            @test gas_names(merged) == (:dry_air, :O₃)
            test_same_optical_depths(model, merged, Float64; rtol = 1e-10)
        end
    end
end

end # module
