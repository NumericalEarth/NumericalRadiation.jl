# Optional compiler regression test. Run with NumericalRadiation, Reactant,
# KernelAbstractions, CUDA, Enzyme, and Test available in the active environment.
# CUDA supplies Reactant's kernel-raising integration even on the CPU backend.
using NumericalRadiation
using Reactant
using KernelAbstractions
using CUDA
using Enzyme
using Test

Reactant.set_default_backend("cpu")

@inline function lookup_value(model::EcCKDTabulatedGasOpticsModel, query)
    return longwave_source(model, 1, query, source_table_bracket(model, query))
end

@inline function lookup_value(cloud::SpectralCloudOptics, query)
    return first(cloud_layer_optics(cloud, 1, effective_radius_bracket(cloud, query)))
end

@kernel function lookup_values_kernel!(output, queries, model)
    i = @index(Global, Linear)
    @inbounds output[i] = lookup_value(model, queries[i])
end

function lookup_loss!(output, queries, model)
    backend = KernelAbstractions.get_backend(output)
    lookup_values_kernel!(backend, 1)(output, queries, model; ndrange=length(queries))
    return sum(abs2, output)
end

function lookup_gradient!(output, doutput, queries, dqueries, model)
    doutput .= 0
    dqueries .= 0
    _, value = Enzyme.autodiff(Enzyme.ReverseWithPrimal, lookup_loss!, Enzyme.Active,
                              Enzyme.Duplicated(output, doutput),
                              Enzyme.Duplicated(queries, dqueries), Enzyme.Const(model))
    return value, dqueries
end

@testset "Reactant fixed lookup derivatives" begin
    gas = EcCKDTabulatedGasOpticsModel(
        names = (:dry_air,),
        pressure_grid = [10_000.0, 100_000.0],
        temperature_grid = [200.0, 300.0],
        longwave_absorption = ones(1, 1, 2, 2),
        shortwave_absorption = ones(1, 1, 2, 2),
        longwave_source_temperature_grid = [200.0, 230.0, 270.0, 300.0],
        longwave_source_table = [10.0 20.0 60.0 100.0],
        lookup_search = FixedBinarySearch(),
    )
    cloud = SpectralCloudOptics([1e-6, 3e-6, 7e-6, 10e-6], [1.0 4.0 8.0 15.0],
                                zeros(1, 4), zeros(1, 4); lookup_search=FixedBinarySearch())

    for (name, model, queries) in (("Planck source", gas, [150.0, 215.0, 255.0, 285.0, 350.0]),
                                  ("cloud radius", cloud, [0.5e-6, 2e-6, 5e-6, 9e-6, 12e-6]))
        @testset "$name" begin
            # Queries lie away from knots and clamp transitions. Include both
            # ends to check Planck extrapolation and clamped cloud derivatives.
            expected = lookup_value.(Ref(model), queries)
            difference_gradient = map(queries) do x
                step = abs(x) * 1e-5
                (lookup_value(model, x + step)^2 - lookup_value(model, x - step)^2) / (2step)
            end
            rmodel = Reactant.to_rarray(model)
            rqueries = Reactant.to_rarray(queries)
            output = Reactant.to_rarray(zero(queries))
            doutput, dqueries = zero(output), zero(rqueries)
            println("Compiling $name forward lookup"); flush(stdout)
            forward = Reactant.@compile raise=true raise_first=true lookup_loss!(output, rqueries, rmodel)
            @test Float64(forward(output, rqueries, rmodel)) ≈ sum(abs2, expected)
            @test Array(output) ≈ expected
            println("Compiling $name reverse derivative"); flush(stdout)
            reverse = Reactant.@compile raise=true raise_first=true lookup_gradient!(output, doutput, rqueries, dqueries, rmodel)
            for repetition in 1:2
                value, gradient = reverse(output, doutput, rqueries, dqueries, rmodel)
                @test Float64(value) ≈ sum(abs2, expected)
                @test Array(gradient) ≈ difference_gradient rtol=1e-6
            end
        end
    end
end

# At an interior node the interpolant has a kink. Either one-sided slope is a valid derivative there; zero is not.
@inline function lookup_value(model::EcCKDTabulatedGasOpticsModel, query, ::Val{:pressure})
    stencil = gas_optics_stencil(model, query, 251.0, 2e-3)
    return longwave_optical_depth(model, 1, (; dry_air = 1.0, H₂O = 1.0), stencil)
end

@inline function lookup_value(model::EcCKDTabulatedGasOpticsModel, query, ::Val{:temperature})
    stencil = gas_optics_stencil(model, 30_000.0, query, 1e-3)
    return longwave_optical_depth(model, 1, (; dry_air = 1.0, H₂O = 1.0), stencil)
end

@inline function lookup_value(model::EcCKDTabulatedGasOpticsModel, query, ::Val{:water_vapor})
    stencil = gas_optics_stencil(model, 30_000.0, 251.0, query)
    return longwave_optical_depth(model, 1, (; dry_air = 1.0, H₂O = 1.0), stencil)
end

@inline lookup_value(model, query, ::Val{:source}) = lookup_value(model, query)

struct TableAxis{M, A}
    model :: M
    axis :: A
end

NumericalRadiation.Adapt.@adapt_structure TableAxis

@inline lookup_value(table::TableAxis, query) = lookup_value(table.model, query, table.axis)

@testset "Reactant lookup derivatives at the table nodes" begin
    pressure = [10_000.0, 20_000.0, 40_000.0, 80_000.0]
    temperature = [200.0, 220.0, 240.0, 260.0, 280.0]
    water_vapor = [1e-4, 1e-3, 1e-2, 1e-1]
    convex(n) = [Float64(i)^2 for i in 1:n]
    absorption = [i^2 + j^2 for g in 1:1, gas in 1:2, i in 1:4, j in 1:5] .* 1.0
    vapor_absorption = [i^2 + j^2 + k^2 for g in 1:1, i in 1:4, j in 1:5, k in 1:4] .* 1.0
    tables(search, grid) = EcCKDTabulatedGasOpticsModel(; names = (:dry_air, :H₂O), pressure_grid = pressure, temperature_grid = grid,
                                                        longwave_absorption = absorption, shortwave_absorption = absorption,
                                                        water_vapor_mole_fraction_grid = water_vapor,
                                                        longwave_water_vapor_absorption = vapor_absorption,
                                                        shortwave_water_vapor_absorption = vapor_absorption,
                                                        longwave_source_temperature_grid = temperature,
                                                        longwave_source_table = reshape(convex(5), 1, 5), lookup_search = search)
    by_pressure = permutedims(repeat(temperature, 1, 4))
    for search in (FixedBinarySearch(), DirectIndexing()), (layout, grid) in (("vector", temperature), ("matrix", by_pressure)),
        (axis, nodes) in ((:source, temperature), (:temperature, temperature), (:water_vapor, water_vapor), (:pressure, pressure))
        table = TableAxis(tables(search, grid), Val(axis))
        inside = nodes[2:end-1]
        queries = vcat(inside, inside .* 1.003)
        slope(x, s) = (h = s * 1e-6 * x; (lookup_value(table, x + h)^2 - lookup_value(table, x)^2) / h)
        right, left = slope.(queries, 1), slope.(queries, -1)
        rtable, rqueries = Reactant.to_rarray(table), Reactant.to_rarray(queries)
        output = Reactant.to_rarray(zero(queries))
        reverse = Reactant.@compile raise=true raise_first=true lookup_gradient!(output, zero(output), rqueries, zero(rqueries), rtable)
        _, gradient = reverse(output, zero(output), rqueries, zero(rqueries), rtable)
        gradient = Array(gradient)
        println(nameof(typeof(search)), " ", layout, " ", axis, " reverse ", gradient, " left ", left, " right ", right); flush(stdout)
        @test all(isapprox(g, l; rtol = 1e-4) || isapprox(g, r; rtol = 1e-4) for (g, l, r) in zip(gradient, left, right))
        @test Array(output) ≈ lookup_value.(Ref(table), queries)
    end
end
