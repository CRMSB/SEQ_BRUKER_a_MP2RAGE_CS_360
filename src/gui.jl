"""
    SEQ_BRUKER_a_MP2RAGE_CS_360.GUI

Browser interface (Bonito + WGLMakie) for the `reco_mp2rage` app: browse to a Bruker scan,
set the reconstruction parameters, run, and view the resulting maps.

    reco_mp2rage --gui                       # from the terminal
    SEQ_BRUKER_a_MP2RAGE_CS_360.GUI.run()    # from Julia
"""
module GUI

using Bonito
# only the plotting API: Makie also exports Button, Slider, Checkbox, TextField (clash with Bonito)
using WGLMakie: WGLMakie, Figure, Axis, image!, Colorbar, DataAspect, reset_limits!
interval(a, b) = WGLMakie.:(..)(a, b)    # image extent a..b (mm)
using NIfTI
using ..CLI: RecoConfig, run_reco, check, UsageError

# ================================================================ Bruker scan description
# Read a few JCAMP-DX parameters (acqp / method) without parsing the whole file.
function jcamp_value(file, key)
    isfile(file) || return nothing
    lines = readlines(file)
    i = findfirst(l -> startswith(l, "##\$$key="), lines)
    i === nothing && return nothing
    v = split(lines[i], '='; limit = 2)[2]
    # array/string values are on the next line: ##$KEY=( 64 ) \n <value>
    startswith(v, "(") && i < length(lines) && (v = lines[i+1])
    return strip(v, ['<', '>', ' '])
end

"Description of a Bruker scan folder, or `nothing` if `dir` is not one."
function bruker_scan_info(dir)
    acqp = joinpath(dir, "acqp")
    isfile(acqp) || return nothing
    protocol = something(jcamp_value(acqp, "ACQ_protocol_name"), "?")
    # method (sequence binary) name, e.g. "User:a_MP2RAGE_CS_360": unlike the protocol
    # name, it cannot be renamed by the user
    method = something(jcamp_value(acqp, "ACQ_method"), "")
    scan = something(jcamp_value(acqp, "ACQ_scan_name"), "")
    cs = jcamp_value(joinpath(dir, "method"), "PVM_EncCSUndersampling")
    return (; protocol, scan, cs = cs === nothing ? nothing : tryparse(Float64, cs),
            date = Libc.strftime("%Y-%m-%d %H:%M", mtime(acqp)),
            mp2rage = occursin("a_MP2RAGE_CS_360", method), has_raw = isfile(joinpath(dir, "rawdata.job0")))
end

# ================================================================ folder browser
const MAX_ENTRIES = 500
const BTN = "padding:2px 8px; margin-right:4px; cursor:pointer;"

function shortcuts()
    s = ["Home" => homedir()]
    for d in (Sys.isapple() ? ["/Volumes"] : ["/mnt", "/media", "/data"])
        isdir(d) && push!(s, basename(d) => d)
    end
    return s
end

"Sub-directories of `path` sorted naturally (2 before 10), hidden ones excluded."
function subdirs(path)
    names = filter(n -> !startswith(n, ".") && isdir(joinpath(path, n)), readdir(path))
    key(n) = (p = tryparse(Int, n); p === nothing ? (1, 0, lowercase(n)) : (0, p, ""))
    return sort(names; by = key)
end

"""
    folder_browser(path, selected; select_scans)

Server-side directory browser. `path` is the folder shown, `selected` the folder chosen.
With `select_scans = true`, a click on a Bruker scan selects it instead of entering it.
"""
function folder_browser(path::Observable{String}, selected::Observable{String}; select_scans::Bool)
    goto = Observable("")                    # set from JavaScript by clicks
    on(goto) do p
        if select_scans && bruker_scan_info(p) !== nothing
            selected[] = p
        elseif isdir(p)
            path[] = p
        end
    end
    # output browser: the folder shown is the folder selected
    select_scans || on(p -> (selected[] = p), path; update = true)
    field = TextField(path[]; style = Styles("width" => "100%", "box-sizing" => "border-box"))
    on(v -> isdir(v) ? (path[] = abspath(v)) : nothing, field.value)
    on(p -> field.value[] != p && (field.value[] = p), path)

    click(p) = js"event => $(goto).notify($(p))"
    entry(label, p; style = "") = DOM.div(label; onclick = click(p),
        style = "padding:3px 6px; cursor:pointer; border-bottom:1px solid #eee; $style")

    listing = map(path, selected) do p, sel
        names = try
            subdirs(p)
        catch e
            return DOM.div("Cannot read $p: $(sprint(showerror, e))"; style = "color:#b00")
        end
        items = Any[]
        for n in first(names, MAX_ENTRIES)
            full = joinpath(p, n)
            info = bruker_scan_info(full)
            if info === nothing
                push!(items, entry("📁 $n", full))
            else
                cs = info.cs === nothing || info.cs >= 100 ? "full" : "CS $(Int(round(info.cs))) %"
                label = "$n — $(info.protocol)  $(info.scan)  [$cs]  $(info.date)" *
                        (info.has_raw ? "" : "  (no rawdata)")
                style = (full == sel ? "background:#cde4ff;" : "") *
                        (info.mp2rage ? "font-weight:bold;" : "color:#888;")
                push!(items, entry("🧲 $label", full; style))
            end
        end
        length(names) > MAX_ENTRIES && push!(items, DOM.div("… $(length(names) - MAX_ENTRIES) more folders"))
        isempty(items) && push!(items, DOM.div("(no sub-folder)"; style = "color:#888; padding:3px 6px"))
        return DOM.div(items...)
    end

    extra = Any[]
    if !select_scans               # output: create a sub-folder and enter it
        newname = TextField(""; placeholder = "new folder name", style = Styles("width" => "150px"))
        create = Button("New folder")
        on(create.value) do _
            name = strip(newname.value[])
            (isempty(name) || occursin('/', name)) && return
            newdir = joinpath(path[], name)
            try
                mkpath(newdir); path[] = newdir; newname.value[] = ""
            catch e
                @warn "Cannot create $newdir" exception = e
            end
        end
        push!(extra, DOM.span(" "), newname, create)
    end
    bar = DOM.div(
        DOM.button("↑"; onclick = js"event => $(goto).notify($(map(dirname, path)).value)", style = BTN),
        (DOM.button(name; onclick = click(d), style = BTN) for (name, d) in shortcuts())..., extra...;
        style = "margin:4px 0")
    return DOM.div(field, bar, DOM.div(listing; style = "max-height:260px; overflow-y:auto; border:1px solid #ccc"))
end

# ================================================================ result viewer
const IMAGES = ["T1map" => "T₁ (ms)", "UNIT1" => "UNI (a.u.)",
                "inv-1-mag_MP2RAGE" => "TI₁ magnitude (a.u.)", "inv-2-mag_MP2RAGE" => "TI₂ magnitude (a.u.)"]
const ORIENTATIONS = ["axial (x, y)" => 3, "coronal (x, z)" => 2, "sagittal (y, z)" => 1]

"Display range of each image type (T₁ in ms, UNI in [-0.5, 0.5]); `nothing`: robust maximum."
const CRANGE = Dict("T1map" => (0f0, 3000f0), "UNIT1" => (-0.5f0, 0.5f0))

"""
    viewer_model(subdir)

Widgets and the single `view` observable of the result viewer (no layout), so that the
reactive part can be exercised without a browser.
"""
function viewer_model(subdir::AbstractString)
    sub = basename(subdir)
    files = Dict(k => joinpath(subdir, "anat", "$(sub)_$k.nii.gz") for (k, _) in IMAGES)
    available = [p for p in IMAGES if isfile(files[p.first])]
    isempty(available) && return nothing

    image_dd = Dropdown(available; option_to_string = last)
    orient_dd = Dropdown(ORIENTATIONS; option_to_string = first)
    volume = map(image_dd.value) do (k, _)
        ni = niread(files[k])
        data = Float32.(ni.raw[:, :, :, 1])
        crange = get(CRANGE, k, nothing)
        crange === nothing && (crange = (0f0, Float32(quantile_robust(data, 0.995))))
        (; data, vox = Float64.(ni.header.pixdim[2:4]), crange)
    end
    # one slider per orientation (all images of a result have the same size)
    dims = size(volume[].data)
    sliders = [Slider(1:dims[d]; value = cld(dims[d], 2)) for d in 1:3]
    # everything displayed is derived at once: image, extents and title stay consistent
    view = map(volume, orient_dd.value, (sl.value for sl in sliders)...) do v, (_, d), s...
        n = size(v.data, d)
        k = clamp(s[d], 1, n)
        a, b = filter(!=(d), 1:3)
        (img = collect(selectdim(v.data, d, k)),
         x = interval(0.0, size(v.data, a) * v.vox[a]), y = interval(0.0, size(v.data, b) * v.vox[b]),
         title = "slice $k / $n", crange = v.crange)
    end
    return (; image_dd, orient_dd, sliders, view)
end

"Viewer of the NIfTI maps of a qBIDS result folder `OUTPUT/sub`."
function result_viewer(subdir::AbstractString)
    m = viewer_model(subdir)
    m === nothing && return DOM.div("No result found in $subdir")
    fig = Figure(size = (620, 520))
    ax = Axis(fig[1, 1]; aspect = DataAspect(), xlabel = "position (mm)", ylabel = "position (mm)",
              title = map(v -> v.title, m.view))
    im = image!(ax, map(v -> v.x, m.view), map(v -> v.y, m.view), map(v -> v.img, m.view);
                interpolate = false, colorrange = map(v -> v.crange, m.view),
                colormap = map(p -> p[1] == "T1map" ? :viridis : :grays, m.image_dd.value))
    Colorbar(fig[1, 2], im; label = map(last, m.image_dd.value))
    on(_ -> reset_limits!(ax), m.orient_dd.value)

    slider_dom(d) = DOM.span(m.sliders[d]; style = map(o -> o[2] == d ? "" : "display:none", m.orient_dd.value))
    return DOM.div(
        DOM.div(DOM.span("Image "), m.image_dd, DOM.span(" Orientation "), m.orient_dd,
                DOM.span(" Slice "), slider_dom(1), slider_dom(2), slider_dom(3); style = "margin-bottom:6px"),
        fig)
end

"Upper intensity quantile, without allocating a sorted copy of the whole volume."
function quantile_robust(a, q)
    v = filter(x -> isfinite(x) && x > 0, vec(a[1:4:end]))
    isempty(v) && return 1.0
    return partialsort!(v, max(1, round(Int, q * length(v))))
end

# ================================================================ application
function app(cfg0::RecoConfig = RecoConfig(); start::AbstractString = pwd())
    return App(title = "MP2RAGE reconstruction") do session
        # both browsers start in the folder where the GUI was launched; if it is a Bruker
        # scan, it is selected as input and its parent folder is shown
        is_scan = bruker_scan_info(start) !== nothing
        input_path = Observable(is_scan ? dirname(start) : start); input = Observable(is_scan ? start : "")
        output_path = Observable(is_scan ? dirname(start) : start); output = Observable("")
        sub = TextField("sub-01")
        mean_nr = Checkbox(cfg0.mean_NR); slab = Checkbox(cfg0.slab_correction); cs = Checkbox(cfg0.cs)
        lambda = NumberInput(cfg0.lambda); iterations = NumberInput(Float64(cfg0.iterations))
        solvers = ["fista", "admm"]; norms = ["none", "measurement"]
        solver = Dropdown(solvers; index = findfirst(==(cfg0.solver), solvers))
        normalize = Dropdown(norms; index = findfirst(==(cfg0.normalize_reg), norms))
        run_btn = Button("Run reconstruction"; style = Styles("font-size" => "1.1em", "padding" => "6px 16px"))
        status = Observable{Any}(DOM.span("Select a scan, an output folder and a subject name."))
        viewer = Observable{Any}(DOM.div("The result will be displayed here."; style = "color:#888"))
        running = Ref(false)

        on(run_btn.value) do _
            running[] && return
            cfg = RecoConfig(mean_NR = mean_nr.value[], slab_correction = slab.value[], cs = cs.value[],
                             lambda = lambda.value[], iterations = round(Int, iterations.value[]),
                             solver = solver.value[], normalize_reg = normalize.value[])
            msg = isempty(input[]) ? "Select a Bruker scan (click on a 🧲 line)." :
                  isempty(output[]) ? "Select an output folder." :
                  isempty(strip(sub.value[])) ? "Enter a subject name." : ""
            if isempty(msg)
                try
                    check(cfg)
                catch e
                    e isa UsageError || rethrow()
                    msg = e.msg
                end
            end
            isempty(msg) || return (status[] = DOM.span("⚠ $msg"; style = "color:#b00"))

            running[] = true
            t0 = time()
            timer = Timer(0; interval = 1) do _
                status[] = DOM.span("⏳ Reconstruction running… $(round(Int, time() - t0)) s")
            end
            @async begin               # waits on the main thread, the work runs on another one
                try
                    task = Threads.@spawn run_reco(input[], output[], sub.value[], cfg)
                    out = fetch(task)
                    close(timer)
                    status[] = DOM.span("✅ Done in $(round(Int, time() - t0)) s — $out"; style = "color:#060")
                    viewer[] = result_viewer(out)
                    notify(output_path)       # refresh the output listing (new subject folder)
                catch e
                    close(timer)
                    err = e isa TaskFailedException ? e.task.result : e
                    @error "Reconstruction failed" exception = err
                    status[] = DOM.span("❌ $(sprint(showerror, err))"; style = "color:#b00; white-space:pre-wrap")
                finally
                    running[] = false
                end
            end
        end

        row(label, w) = DOM.div(DOM.span(label; style = "display:inline-block; width:190px"), w;
                                style = "margin:3px 0")
        show_path(o) = DOM.div(map(p -> isempty(p) ? "— none —" : p, o);
                               style = "font-family:monospace; background:#f4f4f4; padding:3px 6px; margin-top:4px")
        return DOM.div(
            DOM.h2("MP2RAGE reconstruction → qBIDS"),
            Grid(
                Card(DOM.div(DOM.h3("1. Bruker scan"),
                             DOM.small("Click on a 🧲 line to select the scan (bold: MP2RAGE)."),
                             folder_browser(input_path, input; select_scans = true),
                             DOM.b("Selected scan:"), show_path(input))),
                Card(DOM.div(DOM.h3("2. Output folder"),
                             DOM.small("Navigate to the folder; the current folder is selected."),
                             folder_browser(output_path, output; select_scans = false),
                             DOM.b("Output folder:"), show_path(output)));
                columns = "1fr 1fr"),
            Card(DOM.div(DOM.h3("3. Parameters"),
                         row("Subject name", sub),
                         row("Average repetitions (NR)", mean_nr),
                         row("Slab profile correction", slab),
                         row("Compressed sensing", cs),
                         DOM.div(row("λ (L1, wavelet db2)", lambda), row("Iterations", iterations),
                                 row("Solver", solver), row("λ normalization", normalize);
                                 style = map(c -> c ? "margin-left:24px" : "display:none", cs.value)),
                         DOM.div(run_btn; style = "margin-top:10px"),
                         DOM.div(status; style = "margin-top:8px"))),
            Card(DOM.div(DOM.h3("4. Result"), viewer));
            style = "font-family:sans-serif; max-width:1300px; margin:auto")
    end
end

"Folder where the GUI was launched, as the shell shows it (`\$PWD` keeps symbolic links, `pwd()` resolves them)."
function launch_dir()
    p = get(ENV, "PWD", "")
    return isdir(p) && samefile(p, pwd()) ? p : pwd()
end

"""
    run(; cfg = RecoConfig(), start = launch_dir(), port = 8085, open_browser = true)

Start the interface, with the folder browsers in `start` (default: current directory), on `http://127.0.0.1:port` (next free port if busy) and block until Ctrl-C.
"""
function run(; cfg::RecoConfig = RecoConfig(), start::AbstractString = launch_dir(), port::Int = 8085,
             open_browser::Bool = true)
    start = isdir(start) ? abspath(start) : homedir()
    length(start) > 1 && (start = String(rstrip(start, '/')))   # dirname must not see "…/9/"
    WGLMakie.activate!()
    server = nothing
    for p in port:port+20
        try
            server = Server(app(cfg; start), "127.0.0.1", p)
            break
        catch e
            p == port + 20 && rethrow()
        end
    end
    url = online_url(server, "/")
    @info "MP2RAGE interface running at $url (Ctrl-C to stop)" threads = Threads.nthreads()
    open_browser && Bonito.HTTPServer.openurl(url)
    try
        wait(server)
    catch e
        e isa InterruptException || rethrow()
    finally
        close(server)
    end
    return 0
end

end # module GUI
