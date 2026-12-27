import Foundation

extension DesignTheme {
    /// Embedded so command-line builds and the packaged application use identical data.
    /// This is a complete v2 document, decoded through the same gate as an imported file.
    public static let glass = try! DesignTheme.decode(
        Data(
            #"""
            {
              "version":2, "name":"Glass",
              "metrics":{
                "radius.xsmall":2,
                "radius.small":4,
                "radius.row":6,
                "radius.medium":8,
                "radius.card":10,
                "radius.sheet":14,
                "spacing.xxs":2,
                "spacing.xs":4,
                "spacing.s":8,
                "spacing.m":12,
                "spacing.l":16,
                "spacing.xl":20,
                "spacing.xxl":24,
                "spacing.xxxl":32,
                "duration.glide":0.3,
                "duration.searchResults":0.45,
                "duration.remote":0.35,
                "duration.flight":0.42,
                "duration.splitOpen":0.28,
                "duration.splitClose":0.24,
                "duration.splitReset":0.2,
                "duration.panelOpen":0.22,
                "duration.panelClose":0.18,
                "duration.fold":0.24,
                "duration.scroll":0.22,
                "duration.zoomStep":0.16,
                "duration.appsGlide":0.34,
                "duration.fade":0.18,
                "duration.previewZoom":0.16,
                "duration.progress":0.16,
                "duration.indeterminate":1.2,
                "duration.hoverIn":0.085,
                "duration.hoverOut":0.14,
                "contextMenuWidth":270,
                "settingsFormWidth":737, "settingsRowHeight":44, "settingsGroupRadius":13, "terminalHeaderHeight":36, "columnWidth":218, "columnHeight":34, "columnIconSize":22, "columnPreviewWidth":324, "terminalLineSpacing":1.35, "settingsSidebarWidth":228, "backdropAngle":22,"selectionAngle":90,"windowInset":10,"gutter":8, "paneRadius":15, "sidebarRadius":23, "sidebarWidth":210,
                "sidebarSelectionRadius":14, "sidebarRowHeight":32, "tabHeight":35, "tabRadius":14,
                "controlHeight":36, "controlRadius":18, "toolbarHeight":62, "pathHeight":51,
                "density":1, "rowRadius":8, "rowHeight":35, "splitRowHeight":27,
                "rowInset":14, "nameGap":11, "rowTop":5, "rowTextSize":13.6, "metadataSize":12.5,
                "headerHeight":28, "headerTextSize":12, "statusHeight":35,
                "fontSize":13, "motion":1, "shadowBlur":4, "shadowOffset":1,
                "borderWidth":0.65, "blur":0, "splitGap":9,
                "rowIconSize":26,"splitRowIconSize":22,"compactListWidth":600,"dateWidth":204,"kindWidth":170,"sizeWidth":107
              },
              "options":{
                "settingsForm":"grouped", "onboarding":"compact", "settingsNavigation":"sidebar","navigation":"separate", "sidebarPicker":"compact", "controls":"frost",
                "tabs":"capsule", "sidebarIcons":"symbols", "selection":"gradient",
                "rows":"plain", "status":"minimal", "font":"system", "material":"frost",
                "backdrop":"gradient", "detailColumns":"adaptive"
              },
              "symbols":{
                "context.open":"arrow.up.forward.app", "context.openWith":"app", "context.bookmarks":"tray.and.arrow.down",
                "context.document-properties":"info.circle", "context.edit-paste":"doc.on.clipboard", "context.configure":"slider.horizontal.3",
                "context.insert-link":"link", "context.tab-close":"xmark.circle", "context.edit-cut":"scissors", "context.edit-duplicate":"plus.square.on.square",
                "context.archive-insert":"archivebox", "context.preferences-desktop-wallpaper":"photo", "context.link":"link"
              },
              "light":{
                "colors":{
                  "windowBackground":"#c8e5fd","viewBackground":"#feffff","alternateRow":"#f0f6ff",
                  "selection":"#0878ed","selectionText":"#ffffff","text":"#152338","secondaryText":"#48576c",
                  "accent":"#006be8","panel":"#f0f6ff","sidebar":"#f0f6ff","hover":"#d7e9ff","folderTint":"#168bee",
                  "border":"#dbe4f2","shadow":"#000000","frost":"#ffffff","scrim":"#0b121e","panelScrim":"#0b1626","previewScrim":"#0b1626"
                },
                "opacity":{"panelScrim":0.25,"previewScrim":0.29,"scrim":0.23,"top":0.87,"bottom":0.54,"border":0.97,"shadow":0.10},
                "gradients":{"window":["#c8e5fd","#e4defa"],"selection":["#2496ff","#0068ec"]},
                "lights":[
                  {"x":0.0383333333,"y":0.06,"radius":0.4,"color":"#ffffff","alpha":0.70},
                  {"x":0.1458333333,"y":0.5013333333,"radius":0.344,"color":"#7fafff","alpha":0.36},
                  {"x":0.0458333333,"y":0.9066666667,"radius":0.4266666667,"color":"#f6afde","alpha":0.55},
                  {"x":0.4491666667,"y":0.0053333333,"radius":0.5,"color":"#95f6e5","alpha":0.37},
                  {"x":0.9083333333,"y":0.0026666667,"radius":0.4533333333,"color":"#fabbe8","alpha":0.28}
                ]
              },
              "dark":{
                "colors":{
                  "windowBackground":"#233d61","viewBackground":"#17202b","alternateRow":"#222d3c",
                  "selection":"#0878ed","selectionText":"#ffffff","text":"#eff5ff","secondaryText":"#c0cfe4",
                  "accent":"#65b7ff","panel":"#222d3c","sidebar":"#222d3c","hover":"#25466d","folderTint":"#168bee",
                  "border":"#394659","shadow":"#000000","frost":"#ffffff","scrim":"#0b121e","panelScrim":"#0b1626","previewScrim":"#0b1626"
                },
                "opacity":{"panelScrim":0.25,"previewScrim":0.29,"scrim":0.42,"top":0.10,"bottom":0.07,"border":0.22,"shadow":0.10},
                "gradients":{"window":["#233d61","#302a53"],"selection":["#2496ff","#0068ec"]},
                "lights":[
                  {"x":0.0383333333,"y":0.06,"radius":0.4,"color":"#ffffff","alpha":0.12},
                  {"x":0.1458333333,"y":0.5013333333,"radius":0.344,"color":"#7fafff","alpha":0.21},
                  {"x":0.0458333333,"y":0.9066666667,"radius":0.4266666667,"color":"#f6afde","alpha":0.18},
                  {"x":0.4491666667,"y":0.0053333333,"radius":0.5,"color":"#95f6e5","alpha":0.37},
                  {"x":0.9083333333,"y":0.0026666667,"radius":0.4533333333,"color":"#fabbe8","alpha":0.28}
                ]
              }
            }
            """#.utf8))
}
