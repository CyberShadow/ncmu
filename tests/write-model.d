module write_model;

import std.file : readText;
import std.stdio : File;

import ncmu.model.json : parseModel;
import ncmu.model.writer : writeModel;

void main(string[] args)
{
    auto model = parseModel(readText(args[1]));
    auto file = File(args[2], "wb");
    writeModel(model, file);
}
