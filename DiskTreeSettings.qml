import QtQuick
import qs.Modules.Plugins

PluginSettings {
    id: root
    pluginId: "diskTree"

    SelectionSetting {
        settingKey: "window"
        label: "Compare with"
        description: "Growth is the difference between now and this many days ago."
        options: [
            {
                label: "7 days ago",
                value: "7"
            },
            {
                label: "30 days ago",
                value: "30"
            }
        ]
        defaultValue: "7"
    }

    SelectionSetting {
        settingKey: "scanHours"
        label: "Scan the disk"
        description: "Scans run at the lowest priority, so they stay out of your way."
        options: [
            {
                label: "Every 6 hours",
                value: "6"
            },
            {
                label: "Once a day",
                value: "24"
            },
            {
                label: "Only when I press Scan now",
                value: "0"
            }
        ]
        defaultValue: "24"
    }

    SliderSetting {
        settingKey: "warnGb"
        label: "Warn me about growth"
        description: "Sends a notification when a folder grows by more than this in the period above. 0 turns it off."
        defaultValue: 2
        minimum: 0
        maximum: 20
        unit: " GB"
    }

    SliderSetting {
        settingKey: "minMb"
        label: "Smallest suggestion"
        description: "Smaller items are not worth your time, so they are left out. Applies from the next scan."
        defaultValue: 200
        minimum: 50
        maximum: 1000
        unit: " MB"
    }

    StringSetting {
        settingKey: "ignore"
        label: "Never suggest"
        description: "Folders or names to leave out of the suggestions, separated by commas. Applies from the next scan."
        placeholder: "~/Pictures, LibreOffice"
        defaultValue: ""
    }

    SliderSetting {
        settingKey: "opacity"
        label: "Background opacity"
        defaultValue: 92
        minimum: 30
        maximum: 100
        unit: "%"
    }
}
