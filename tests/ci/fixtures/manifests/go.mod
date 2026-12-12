module example.com/fixture

go 1.22

require (
    github.com/Example/Mod v1.2.3
    golang.org/x/text v0.14.0 // indirect
)

replace github.com/Example/Local => ../local
