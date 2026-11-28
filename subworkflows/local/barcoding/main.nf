/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    IMPORT MODULES / SUBWORKFLOWS / FUNCTIONS
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/
include { CELLPROFILER_ILLUMCALC } from '../../../modules/local/cellprofiler/illumcalc'
include { ILLUM_MEANILLUM } from '../../../modules/local/illum/meanillum'
include { QC_MONTAGEILLUM as QC_MONTAGEILLUM_BARCODING } from '../../../modules/local/qc/montageillum'
include { QC_MONTAGEILLUM as QC_MONTAGE_ALIGNFAIL_BARCODING } from '../../../modules/local/qc/montageillum'
include { QC_MONTAGEILLUM as QC_MONTAGE_STITCHCROP_BARCODING } from '../../../modules/local/qc/montageillum'
include { CELLPROFILER_ILLUMAPPLY as CELLPROFILER_ILLUMAPPLY_BARCODING } from '../../../modules/local/cellprofiler/illumapply'
include { CELLPROFILER_PREPROCESS } from '../../../modules/local/cellprofiler/preprocess'
include { CELLPROFILER_PLUGINS_UPDATE } from '../../../modules/local/cellprofiler_plugins/update'
include { QC_PREPROCESS } from '../../../modules/local/qc/preprocess'
include { FIJI_STITCHCROP } from '../../../modules/local/fiji/stitchcrop'
include { QC_BARCODEALIGN } from '../../../modules/local/qc/barcodealign'
include { QC_CHECKDUPLICATEIMAGES as QC_CHECKDUPLICATES_ILLUMCALC_BARCODING } from '../../../modules/local/qc/checkduplicateimages'
include { QC_CHECKDUPLICATEIMAGES as QC_CHECKDUPLICATES_ILLUMAPPLY_BARCODING } from '../../../modules/local/qc/checkduplicateimages'
include { QC_CHECKDUPLICATEIMAGES as QC_CHECKDUPLICATES_PREPROCESS } from '../../../modules/local/qc/checkduplicateimages'
include { expandImageChannels; buildLoadDataMetadata } from '../utils_nfcore_nf-pooled-cellpainting_pipeline'

workflow BARCODING {
    take:
    ch_samplesheet_sbs
    barcoding_illumcalc_cppipe
    barcoding_illumapply_cppipe
    barcoding_preprocess_cppipe
    barcodes
    outdir
    barcoding_illumapply_grouping
    barcoding_shift_threshold
    barcoding_corr_threshold
    acquisition_geometry_rows
    acquisition_geometry_columns
    callbarcodes_plugin
    compensatecolors_plugin
    callbarcodes_plugin_default
    compensatecolors_plugin_default
    update_cellprofiler_plugins
    cellprofiler_plugins_repo
    fiji_stitchcrop_script
    barcoding_round_or_square
    barcoding_quarter_if_round
    barcoding_overlap_pct
    barcoding_scalingstring
    barcoding_imperwell
    barcoding_rows
    barcoding_columns
    barcoding_stitchorder
    tileperside
    final_tile_size
    barcoding_xoffset_tiles
    barcoding_yoffset_tiles
    compress
    phenix
    barcoding_channame
    qc_barcoding_passed
    distributeillum
    skipillum

    main:
    // --distributeillum: well | channel | wellandchannel (unset = per plate)
    def split_by_well = distributeillum in ['well', 'wellandchannel']
    def split_by_channel = distributeillum in ['channel', 'wellandchannel']
    ch_versions = channel.empty()
    ch_cropped_images = channel.empty()

    // Group images by batch, plate, and cycle for illumination calculation - or
    // additionally by well when --distributeillum splits illumcalc into
    // smaller per-well and/or per-channel jobs (averaged back into a per-plate illum below).
    // All channels for a given cycle are processed together
    ch_illumcalc_input = ch_samplesheet_sbs
        .flatMap { meta, image ->
            // One metadata entry per (file, channel) pair - see expandImageChannels().
            // illumcalc's cppipe selects input images named Orig{channel}.
            def entries = expandImageChannels(meta, image, 'Orig')
            // split_by_channel: one group (= one illumcalc job) per channel; a multichannel
            // file is staged into each of its channels' jobs.
            def entry_groups = split_by_channel ? entries.collect { entry -> [entry] } : [entries]
            entry_groups.collect { group_entries ->
                def group_fields = ['batch', 'plate'] + (split_by_well ? ['well'] : []) + ['cycle']
                def id_parts = group_fields.collect { field -> meta[field] }
                if (split_by_channel) {
                    id_parts << group_entries[0].channel
                }
                def group_key = meta.subMap(group_fields) + (split_by_channel ? [channel: group_entries[0].channel] : [:]) + [id: id_parts.join('_')]
                [group_key, group_entries, image]
            }
        }
        .groupTuple()
        .map { meta, images_meta_list, images_list ->
            def image_metas = images_meta_list.flatten()
            def all_channels = image_metas.channel.unique().join(",")
            // Each images_list[i] is staged as images/imgN/ (1-based); this is
            // the disambiguated name the module renames it to (see
            // expandImageChannels/stagedImageName) so generate_load_data_csv.py
            // never has to reverse-engineer which staged copy is which.
            def staged_names = images_meta_list.collect { it[0].filename }
            // Return tuple: (shared meta, channels, cycle, images, load_data metadata, staged names)
            [meta, all_channels, meta.cycle, images_list, buildLoadDataMetadata(meta, image_metas), staged_names]
        }

    if (skipillum) {
        // Skip illumination calculation entirely - read precomputed .npy files
        // from the samplesheet illum_path directory, or (if unset) the workflow's own illum output dir.
        ch_illumination_corrections = ch_samplesheet_sbs
            .map { meta, _image ->
                def illum_dir = meta.illum_path ?: "${outdir}/images/${meta.batch}/illum/${meta.plate}"
                [meta.subMap(['batch', 'plate']), illum_dir]
            }
            .unique()
            .map { plate_key, illum_dir ->
                def npys = files("${illum_dir}/*.npy")
                if (!npys) {
                    error("--skipillum: no .npy illumination files found in ${illum_dir} for plate ${plate_key.batch}/${plate_key.plate}")
                }
                [plate_key, npys]
            }
    }
    else {
        CELLPROFILER_ILLUMCALC(
            ch_illumcalc_input,
            barcoding_illumcalc_cppipe,
            true,
        )
        ch_versions = ch_versions.mix(CELLPROFILER_ILLUMCALC.out.versions)
        // Merge load_data CSVs per plate
        CELLPROFILER_ILLUMCALC.out.load_data_csv.collectFile(keepHeader: true, skip: 1) { meta, csv ->
            def dir = file("${outdir}/workspace/load_data_csv/${meta.batch}/${meta.plate}")
            dir.mkdirs()
            [
                "${dir}/barcoding-illumcalc.load_data.csv",
                csv.text.replaceFirst(/(?m)^(.*)$/) { line ->
                    line[0]
                        .replace('FinalFileName_', '__FINAL__')
                        .replace('FileName_', 'StagedFileName_')
                        .replace('__FINAL__', 'FileName_')
                },
            ]
        }

        if (split_by_well) {
            // Average the per-well illum functions into a single mean function,
            // used downstream exactly like a normal per-plate illumcalc output.
            ch_meanillum_input = CELLPROFILER_ILLUMCALC.out.illumination_corrections
                .map { meta, npy_files ->
                    def plate_key = meta.subMap(['batch', 'plate', 'cycle'])
                    [plate_key + [id: "${plate_key.batch}_${plate_key.plate}_${plate_key.cycle}"], npy_files]
                }
                .groupTuple()
                .map { meta, npy_files_list -> [meta, npy_files_list.flatten().sort { it -> it.name }] }

            ILLUM_MEANILLUM(ch_meanillum_input)
            ch_versions = ch_versions.mix(ILLUM_MEANILLUM.out.versions)
            ch_illumination_corrections = ILLUM_MEANILLUM.out.illumination_corrections
        }
        else if (split_by_channel) {
            // Per-channel jobs already write distinct file names (Illum<channel>.npy), so no
            // averaging is needed - just regroup the files per plate and cycle.
            ch_illumination_corrections = CELLPROFILER_ILLUMCALC.out.illumination_corrections
                .map { meta, npy_files ->
                    def plate_key = meta.subMap(['batch', 'plate', 'cycle'])
                    [plate_key + [id: "${plate_key.batch}_${plate_key.plate}_${plate_key.cycle}"], npy_files]
                }
                .groupTuple()
                .map { meta, npy_files_list -> [meta, npy_files_list.flatten().sort { it -> it.name }] }
        }
        else {
            ch_illumination_corrections = CELLPROFILER_ILLUMCALC.out.illumination_corrections
        }
    }

    //// QC illumination correction profiles ////
    ch_illumination_corrections_qc = ch_illumination_corrections
        .map { meta, npy_files ->
            [meta.subMap(['batch', 'plate']) + [arm: "barcoding"], npy_files]
        }
        .groupTuple()
        .map { meta, npy_files_list ->
            [meta, npy_files_list.flatten().sort { it -> it.name }]
        }

    QC_MONTAGEILLUM_BARCODING(
        ch_illumination_corrections_qc,
        ".*Cycle.*\\.npy\$",
    )
    ch_versions = ch_versions.mix(QC_MONTAGEILLUM_BARCODING.out.versions)

    // Fail the pipeline if any two illumination-correction .npy files for this
    // plate are pixel-identical - a safety net against staging/matching bugs
    // that silently reuse one physical image where a different one should
    // have been produced.
    QC_CHECKDUPLICATES_ILLUMCALC_BARCODING(
        ch_illumination_corrections_qc,
    )
    ch_versions = ch_versions.mix(QC_CHECKDUPLICATES_ILLUMCALC_BARCODING.out.versions)

    // Group images for ILLUMAPPLY based on parameter setting
    // Two modes:
    //   - "site": Group by site (current behavior) - each site processed separately
    //   - "well": Group by well (new behavior) - all sites in a well processed together
    // Site information is always preserved in image metadata for downstream preprocessing
    ch_images_by_site = ch_samplesheet_sbs
        .map { meta, image ->
            // Determine grouping key based on parameter
            def group_key
            def group_id

            if (barcoding_illumapply_grouping == "site") {
                // Site-level grouping (current behavior)
                group_key = meta.subMap(['batch', 'plate', 'well', 'site', 'arm'])
                group_id = "${meta.batch}_${meta.plate}_${meta.well}_Site${meta.site}"
            }
            else {
                // Well-level grouping (new behavior)
                // Site is NOT in the grouping key, but preserved in image metadata
                group_key = meta.subMap(['batch', 'plate', 'well', 'arm'])
                group_id = "${meta.batch}_${meta.plate}_${meta.well}"
            }

            // illumapply's cppipe selects input images named Orig{channel} /
            // Cycle{NN}_Orig{channel}; the Cycle prefix is added downstream by
            // generate_load_data_csv.py when the group spans >1 cycle.
            [group_key + [id: group_id], expandImageChannels(meta, image, 'Orig'), image]
        }
        .groupTuple()
        .map { group_meta, images_meta_list, images_list ->
            def image_metas = images_meta_list.flatten()
            // Get unique cycles and channels for this group
            // For barcoding, we expect multiple cycles
            def all_cycles = image_metas.collect { m -> m.cycle }.findAll { c -> c != null }.unique().sort()
            def unique_cycles = all_cycles.size() > 1 ? all_cycles : null
            def all_channels = image_metas.channel.unique().join(",")
            // See the illumcalc staged_names comment above for why this exists.
            def staged_names = images_meta_list.collect { it[0].filename }

            // Return tuple: (shared meta, channels, cycles, images, load_data metadata, staged names)
            [group_meta, all_channels, unique_cycles, images_list, buildLoadDataMetadata(group_meta, image_metas), staged_names]
        }

    // Group npy files by batch and plate
    // All wells in a plate share the same illumination correction files
    ch_npy_by_plate = ch_illumination_corrections
        .map { meta, npy_files ->
            def group_key = [
                batch: meta.batch,
                plate: meta.plate,
            ]
            [group_key, npy_files]
        }
        .groupTuple()
        .map { meta, npy_files_list ->
            [meta, npy_files_list.flatten().sort { it -> it.name }]
        }

    // Combine images with npy files
    // Each site gets all the npy files for its plate
    ch_illumapply_input = ch_images_by_site
        .map { site_meta, channels, cycles, images, image_metas, staged_names ->
            def plate_key = [
                batch: site_meta.batch,
                plate: site_meta.plate,
            ]
            [plate_key, site_meta, channels, cycles, images, image_metas, staged_names]
        }
        .combine(ch_npy_by_plate, by: 0)
        .map { _plate_key, site_meta, channels, cycles, images, image_metas, staged_names, npy_files ->
            [site_meta, channels, cycles, images, image_metas, staged_names, npy_files]
        }

    CELLPROFILER_ILLUMAPPLY_BARCODING(
        ch_illumapply_input,
        barcoding_illumapply_cppipe,
        true,
    )
    ch_versions = ch_versions.mix(CELLPROFILER_ILLUMAPPLY_BARCODING.out.versions)
    // Merge load_data CSVs per plate
    CELLPROFILER_ILLUMAPPLY_BARCODING.out.load_data_csv.collectFile(keepHeader: true, skip: 1) { meta, csv ->
        def dir = file("${outdir}/workspace/load_data_csv/${meta.batch}/${meta.plate}")
        dir.mkdirs()
        [
            "${dir}/barcoding-illumapply.load_data.csv",
            csv.text.replaceFirst(/(?m)^(.*)$/) { line ->
                line[0]
                    .replace('FinalFileName_', '__FINAL__')
                    .replace('FileName_', 'StagedFileName_')
                    .replace('__FINAL__', 'FileName_')
            },
        ]
    }

    // Fail the pipeline if any two corrected .tiff images for this plate are
    // pixel-identical - see the illumcalc dedup check above for rationale.
    ch_corrected_images_dedup_qc = CELLPROFILER_ILLUMAPPLY_BARCODING.out.corrected_images
        .map { meta, tiff_files, _csv_files ->
            [meta.subMap(['batch', 'plate']) + [arm: "barcoding"], tiff_files]
        }
        .groupTuple()
        .map { meta, tiff_files_list -> [meta, tiff_files_list.flatten().sort { it -> it.name }] }

    QC_CHECKDUPLICATES_ILLUMAPPLY_BARCODING(
        ch_corrected_images_dedup_qc,
    )
    ch_versions = ch_versions.mix(QC_CHECKDUPLICATES_ILLUMAPPLY_BARCODING.out.versions)

    // QC montage of any PNG QC images output by illumapply (optional)
    ch_illumapply_qc = CELLPROFILER_ILLUMAPPLY_BARCODING.out.qc_images
        .map { meta, png_files ->
            [meta.subMap(['batch', 'plate']) + [arm: "barcoding"], png_files]
        }
        .groupTuple()
        .map { meta, png_files_list ->
            [meta, png_files_list.flatten().sort { it -> it.name }]
        }

    QC_MONTAGE_ALIGNFAIL_BARCODING(
        ch_illumapply_qc,
        ".*\\.png\$",
    )
    ch_versions = ch_versions.mix(QC_MONTAGE_ALIGNFAIL_BARCODING.out.versions)

    // QC of barcode alignment
    // First, collect cycle information from the samplesheet to infer num_cycles
    ch_plate_cycles = ch_samplesheet_sbs
        .map { meta, _image ->
            def plate_key = [
                batch: meta.batch,
                plate: meta.plate,
            ]
            [plate_key, meta.cycle]
        }
        .groupTuple()
        .map { plate_key, cycles ->
            def num_cycles = cycles.unique().max()
            [plate_key, num_cycles]
        }

    // Group CSV files by plate for QC analysis, keeping well-CSV correspondence
    ch_qc_barcode_input = CELLPROFILER_ILLUMAPPLY_BARCODING.out.corrected_images
        .map { meta, _images, csv_files ->
            def plate_key = [
                batch: meta.batch,
                plate: meta.plate,
            ]
            // Find the BarcodingApplication_Image.csv file
            def image_csv = csv_files.find { file -> file.name.contains('Image.csv') }
            [plate_key, meta.well, image_csv]
        }
        .groupTuple()
        .combine(ch_plate_cycles, by: 0)
        .map { plate_key, wells, csv_files, num_cycles ->
            def qc_meta = plate_key + [
                arm: "barcoding",
                id: "${plate_key.batch}_${plate_key.plate}",
            ]
            // Remove duplicate wells since we now have site-level data
            def unique_wells = wells.unique()
            [qc_meta, unique_wells, csv_files, num_cycles]
        }

    QC_BARCODEALIGN(
        ch_qc_barcode_input,
        file("${projectDir}/bin/qc_barcode_align.py"),
        barcoding_shift_threshold,
        barcoding_corr_threshold,
        acquisition_geometry_rows,
        acquisition_geometry_columns,
    )
    ch_versions = ch_versions.mix(QC_BARCODEALIGN.out.versions)

    // ILLUMAPPLY outputs may be per site or per well depending on grouping mode
    // PREPROCESS always needs site-level grouping, so we need to regroup if illumapply was grouped by well
    // Extract site information from filenames and regroup by site
    ch_sbs_corr_images = CELLPROFILER_ILLUMAPPLY_BARCODING.out.corrected_images.flatMap { group_meta, images, _csv ->
        // Group images by site based on filename
        def images_by_site = images.groupBy { img ->
            // Extract site from filename: Plate_X_Well_Y_Site_Z_Cycle01_DNA.tiff
            def site_match = (img.name =~ /.*_Site_?(\d+)_Cycle/)
            site_match ? site_match[0][1] as Integer : group_meta.site
        }

        // Create one tuple per site with all its images
        images_by_site.collect { site, site_images ->
            // Create site-specific metadata
            def site_meta = group_meta.clone()
            site_meta.site = site
            site_meta.id = "${group_meta.batch}_${group_meta.plate}_${group_meta.well}_Site${site}"

            // Build image_metas for this site's images. preprocess's cppipe selects
            // input images named Cycle{NN}_{channel} - bare channel name, cycle
            // prefix added by generate_load_data_csv.py from the cycles list.
            def image_metas = site_images.collect { img ->
                def cycle_channel_match = (img.name =~ /.*_Cycle(\d+)_(.+?)\.tiff?$/)
                def cycle = cycle_channel_match ? cycle_channel_match[0][1] as Integer : null
                def channel = cycle_channel_match ? cycle_channel_match[0][2] : 'UNKNOWN'

                [
                    well         : site_meta.well,
                    site         : site,
                    arm          : site_meta.arm,
                    cycle        : cycle,
                    channel      : channel,
                    frame_index  : null,
                    column_prefix: '',
                    filename     : img.name,
                    original_path: "${outdir}/images/${site_meta.batch}/images_aligned/${site_meta.arm}/${site_meta.plate}/${site_meta.plate}-${site_meta.well}/${img.name}",
                ]
            }

            [site_meta, site_images, buildLoadDataMetadata(site_meta, image_metas)]
        }
    }

    //// Barcoding preprocessing ////
    if (update_cellprofiler_plugins) {
        CELLPROFILER_PLUGINS_UPDATE(cellprofiler_plugins_repo)
        ch_versions = ch_versions.mix(CELLPROFILER_PLUGINS_UPDATE.out.versions)

        // Only override with callbarcodes_plugin/compensatecolors_plugin if the user actually
        // changed them from their defaults - otherwise let the freshly-cloned versions through.
        def plugin_overrides = []
        if (callbarcodes_plugin != callbarcodes_plugin_default) {
            plugin_overrides << file(callbarcodes_plugin)
        }
        if (compensatecolors_plugin != compensatecolors_plugin_default) {
            plugin_overrides << file(compensatecolors_plugin)
        }
        def override_names = plugin_overrides.collect { it.name }
        ch_cellprofiler_plugins = CELLPROFILER_PLUGINS_UPDATE.out.plugin_files
            .map { cloned_files -> cloned_files.findAll { !(it.name in override_names) } + plugin_overrides }
    }
    else {
        ch_cellprofiler_plugins = channel.fromPath([callbarcodes_plugin, compensatecolors_plugin]).collect()
    }

    CELLPROFILER_PREPROCESS(
        ch_sbs_corr_images,
        barcoding_preprocess_cppipe,
        barcodes,
        ch_cellprofiler_plugins,
    )
    ch_versions = ch_versions.mix(CELLPROFILER_PREPROCESS.out.versions)
    // Merge load_data CSVs per plate
    CELLPROFILER_PREPROCESS.out.load_data_csv.collectFile(keepHeader: true, skip: 1) { meta, csv ->
        def dir = file("${outdir}/workspace/load_data_csv/${meta.batch}/${meta.plate}")
        dir.mkdirs()
        [
            "${dir}/barcoding-preprocess.load_data.csv",
            csv.text.replaceFirst(/(?m)^(.*)$/) { line ->
                line[0]
                    .replace('FinalFileName_', '__FINAL__')
                    .replace('FileName_', 'StagedFileName_')
                    .replace('__FINAL__', 'FileName_')
            },
        ]
    }

    // Fail the pipeline if any two preprocessed .tiff images for this plate
    // are pixel-identical - see the illumcalc dedup check above for rationale.
    ch_preprocessed_images_dedup_qc = CELLPROFILER_PREPROCESS.out.preprocessed_images
        .map { meta, tiff_files -> [meta.subMap(['batch', 'plate']) + [arm: "barcoding"], tiff_files] }
        .groupTuple()
        .map { meta, tiff_files_list -> [meta, tiff_files_list.flatten().sort { it -> it.name }] }

    QC_CHECKDUPLICATES_PREPROCESS(
        ch_preprocessed_images_dedup_qc,
    )
    ch_versions = ch_versions.mix(QC_CHECKDUPLICATES_PREPROCESS.out.versions)

    //// QC: Barcode preprocessing ////
    // Group preprocessing stats by plate and collect wells
    ch_preprocess_qc_input = CELLPROFILER_PREPROCESS.out.preprocess_stats
        .map { meta, csv_files ->
            def plate_key = [
                batch: meta.batch,
                plate: meta.plate,
            ]
            // Find the BarcodePreprocess_Image.csv and Foci.csv files
            def image_csv = csv_files.find { file -> file.name.contains('BarcodePreprocessing_Image.csv') }
            def foci_csv = csv_files.find { file -> file.name.contains('BarcodePreprocessing_Foci.csv') }
            [plate_key, meta.well, image_csv, foci_csv]
        }
        .groupTuple()
        .combine(ch_plate_cycles, by: 0)
        .map { plate_key, wells, image_csvs, foci_csvs, num_cycles ->
            def qc_meta = plate_key + [
                arm: "barcoding",
                id: "${plate_key.batch}_${plate_key.plate}",
            ]
            // Remove duplicate wells since we now have site-level data
            def unique_wells = wells.unique()
            [qc_meta, unique_wells, image_csvs, foci_csvs, num_cycles]
        }

    QC_PREPROCESS(
        ch_preprocess_qc_input,
        file("${projectDir}/bin/qc_barcode_preprocess.py"),
        barcodes,
        acquisition_geometry_rows,
        acquisition_geometry_columns,
    )
    ch_versions = ch_versions.mix(QC_PREPROCESS.out.versions)

    // STITCH & CROP IMAGES ////
    // PREPROCESS outputs are per site, but STITCHCROP needs all sites together per well
    // Re-group by well before stitching
    ch_preprocess_by_well = CELLPROFILER_PREPROCESS.out.preprocessed_images
        .map { meta, images ->
            // Create well key (without site)
            def well_key = [
                batch: meta.batch,
                plate: meta.plate,
                well: meta.well,
                channels: meta.channels,
                arm: meta.arm,
                id: "${meta.batch}_${meta.plate}_${meta.well}",
            ]
            [well_key, meta.site, images]
        }
        .groupTuple()
        .map { well_meta, site_list, images_list ->
            // Flatten all site images into one list for the well
            // Calculate the starting site number from metadata
            def min_site = site_list.min()
            def enriched_meta = well_meta + [first_site_index: min_site]
            [enriched_meta, images_list.flatten().sort { it -> it.name }]
        }

    FIJI_STITCHCROP(
        ch_preprocess_by_well,
        fiji_stitchcrop_script,
        file("${projectDir}/assets/stitchcrop/well_site_layouts.json"),
        barcoding_round_or_square,
        barcoding_quarter_if_round,
        barcoding_overlap_pct,
        barcoding_scalingstring,
        barcoding_imperwell,
        barcoding_rows,
        barcoding_columns,
        barcoding_stitchorder,
        tileperside,
        final_tile_size,
        barcoding_xoffset_tiles,
        barcoding_yoffset_tiles,
        compress,
        phenix,
        barcoding_channame,
        qc_barcoding_passed,
    )

    // Split cropped images into individual tuples with site in metadata
    // FIJI_STITCHCROP outputs multiple files (one per site) but meta doesn't have site
    // Extract site from filename and create one tuple per site with all its cycle/channel images
    ch_cropped_images = FIJI_STITCHCROP.out.cropped_images
        .flatMap { meta, images ->
            // Group images by site
            def images_by_site = images.groupBy { img ->
                def site_match = (img.name =~ /Site_(\d+)/)
                site_match ? site_match[0][1] as Integer : null
            }

            // Create one tuple per site with all its cycle/channel images
            images_by_site.collect { site, site_images ->
                if (site == null) {
                    log.error("Could not parse site from barcoding cropped images")
                    return null
                }

                // Create new meta with site
                def new_meta = meta.subMap(['batch', 'plate', 'well', 'cycles', 'arm']) + [
                    id: "${meta.batch}_${meta.plate}_${meta.well}_${site}",
                    site: site,
                ]

                [new_meta, site_images]
            }
        }
        .filter { item -> item != null }

    ch_versions = ch_versions.mix(FIJI_STITCHCROP.out.versions)

    // QC montage for stitchcrop results
    ch_stitchcrop_qc = FIJI_STITCHCROP.out.downsampled_images
        .map { meta, tiff_files ->
            [meta.subMap(['batch', 'plate']) + [arm: "barcoding"], tiff_files]
        }
        .groupTuple()
        .map { meta, tiff_files_list ->
            [meta, tiff_files_list.flatten().sort { it -> it.name }]
        }

    QC_MONTAGE_STITCHCROP_BARCODING(
        ch_stitchcrop_qc,
        ".*\\.tiff\$",
    )
    ch_versions = ch_versions.mix(QC_MONTAGE_STITCHCROP_BARCODING.out.versions)

    emit:
    cropped_images = ch_cropped_images // channel: [ val(meta), [ cropped_images ] ]
    versions = ch_versions // channel: [ versions.yml ]
}
